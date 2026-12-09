#!/bin/bash
set -euo pipefail

# Source the upstream entrypoint to get docker_init_database_dir and other functions
source /usr/local/bin/docker-entrypoint.sh

# Mount Point
BASE_DIR="/var/lib/postgresql"

get_bin_path() {
  local version=$1
  echo "/usr/lib/postgresql/$version/bin"
}

log() {
  echo "[ix-postgres-main]      - [$(date +'%Y-%m-%d %H:%M:%S')] - $1" >&2
}

up_log() {
  echo "[ix-postgres-upgrade]   - [$(date +'%Y-%m-%d %H:%M:%S')] - $1" >&2
}

dm_log() {
  echo "[ix-postgres-directory] - [$(date +'%Y-%m-%d %H:%M:%S')] - $1" >&2
}

empty_line() {
  echo ""; echo ""
}

get_data_size() {
  local path=$1
  du -sh "$path" 2>/dev/null | cut -f1
}

# pg_upgrade looks up the running uid by name, which fails for a uid without a passwd entry
# in the image (e.g. 568). Give it one through nss_wrapper for the whole run, the same way the
# upstream entrypoint does for initdb only.
# Preloaded through a symlink, as docker_init_database_dir unsets an LD_PRELOAD matching
# */libnss_wrapper.so and deletes the wrapper's passwd files once initdb is done.
setup_nss_wrapper() {
  local uid gid
  uid=$(id -u)
  gid=$(id -g)

  if getent passwd "$uid" >/dev/null 2>&1; then
    return 0
  fi

  local wrapper="" candidate
  for candidate in /usr/lib/*/libnss_wrapper.so /usr/lib/libnss_wrapper.so; do
    if [ -s "$candidate" ]; then
      wrapper="$candidate"
      break
    fi
  done
  if [ -z "$wrapper" ]; then
    log "ERROR: uid [$uid] has no passwd entry and libnss_wrapper was not found"
    return 1
  fi

  local nss_dir
  if ! nss_dir=$(mktemp -d); then
    log "ERROR: Failed to create a directory for nss_wrapper"
    return 1
  fi

  if ! cp /etc/passwd "$nss_dir/passwd" || ! cp /etc/group "$nss_dir/group"; then
    log "ERROR: Failed to prepare passwd/group files for nss_wrapper"
    return 1
  fi
  echo "postgres:x:$uid:$gid:PostgreSQL:$BASE_DIR:/bin/false" >> "$nss_dir/passwd"
  if ! getent group "$gid" >/dev/null 2>&1; then
    echo "postgres:x:$gid:" >> "$nss_dir/group"
  fi

  if ! ln -s "$wrapper" "$nss_dir/nss-wrapper.so"; then
    log "ERROR: Failed to link [$wrapper] for nss_wrapper"
    return 1
  fi

  export NSS_WRAPPER_PASSWD="$nss_dir/passwd"
  export NSS_WRAPPER_GROUP="$nss_dir/group"
  export LD_PRELOAD="$nss_dir/nss-wrapper.so"
  log "No passwd entry for uid [$uid], providing one through nss_wrapper"
}

# TODO: Remove once postgres 17 is removed from Apps
resolve_timezone() {
  local tz="$1"
  local tz_path="/usr/share/zoneinfo/${tz}"

  if [ ! -e "$tz_path" ]; then
    log "ERROR: Timezone ${tz} not found"
    return 1
  fi

  # If it's a symlink (legacy), resolve it to canonical
  if [ -L "$tz_path" ]; then
    local target
    target=$(readlink -f "$tz_path")
    echo "${target#/usr/share/zoneinfo/}"
  else
    # Already canonical
    echo "$tz"
  fi
}

# TODO: Remove once postgres 17 is removed from Apps
migrate_timezone_parameter() {
  local pgconf="$1"
  local param_name="$2"

  # Extract current value from postgresql.conf
  local current_tz
  current_tz=$(grep -E "^${param_name}\s*=" "$pgconf" | tail -n 1 | sed -E "s|^${param_name}\s*=\s*'([^']+)'.*|\1|")

  if [ -z "$current_tz" ]; then
    log "No [${param_name}] found in config"
    return 0
  fi

  local canonical_tz
  if ! canonical_tz=$(resolve_timezone "$current_tz"); then
    log "ERROR: Failed to resolve timezone [$current_tz]"
    return 1
  fi

  if [ "$current_tz" != "$canonical_tz" ]; then
    log "Migrating parameter [${param_name}] from [${current_tz}] -> [${canonical_tz}]"
    sed -i "s|^${param_name}\s*=\s*'${current_tz}'.*|${param_name} = '${canonical_tz}'|g" "$pgconf"
  else
    log "Parameter [${param_name}] is already canonical - [${current_tz}]"
  fi
}

# TODO: Remove once postgres 17 is removed from Apps
migrate_timezones() {
  local data_dir="$1"
  local pgconf="$data_dir/postgresql.conf"

  if [ ! -f "$pgconf" ]; then
    log "No postgresql.conf found at $pgconf, skipping timezone migration"
    return 0
  fi

  log "Starting timezone migration for $data_dir"
  for param in timezone log_timezone; do
    if ! migrate_timezone_parameter "$pgconf" "$param"; then
      log "WARNING: Timezone migration failed for parameter [$param]"
      return 1
    fi
  done
  log "Timezone migration complete"
}

# Normalizes a comma/space separated library list: strips quotes and $libdir/, drops
# duplicates and empty entries, keeps the order. Prints a comma separated list.
normalize_library_list() {
  echo "$1" | tr ',' '\n' | \
    sed -e "s/[\"']//g" -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s|^\$libdir/||" | \
    awk 'NF && !seen[$0]++' | \
    paste -sd, -
}

# Prints the shared_preload_libraries the old cluster sets in its own data directory, if any.
# postgresql.auto.conf is read last, as it overrides postgresql.conf.
# Libraries preloaded through a config outside the data directory (e.g. Immich's
# /etc/postgresql/postgresql.conf) are not visible here and are detected from the errors instead.
get_old_preload_libraries() {
  local old_data_dir="$1"
  local value="" conf line
  for conf in "$old_data_dir/postgresql.conf" "$old_data_dir/postgresql.auto.conf"; do
    [ -f "$conf" ] || continue
    line=$(grep -E "^[[:space:]]*shared_preload_libraries[[:space:]]*=" "$conf" | tail -n 1 || true)
    [ -n "$line" ] || continue
    value=$(echo "$line" | sed -E "s/^[^=]*=[[:space:]]*//; s/[[:space:]]*#.*$//")
  done
  normalize_library_list "$value"
}

# Prints the libraries pg_upgrade reported as needing shared_preload_libraries.
# Some extensions fail before pg_upgrade writes loadable_libraries.txt: VectorChord errors on
# any query touching a vchordrq index, which pg_upgrade's early relation-info query does.
# That error only shows in pg_upgrade's stdout and its server/internal logs, so all of them are scanned.
# Error formats:
#   could not load library "$libdir/libname": ERROR:  libname must be loaded via shared_preload_libraries
#   connection failure: ERROR:  libname must be loaded via shared_preload_libraries
detect_preload_libraries() {
  local new_data_dir="$1"
  local check_log="$2"

  local files=()
  [ -f "$check_log" ] && files+=("$check_log")
  if [ -d "$new_data_dir/pg_upgrade_output.d" ]; then
    while IFS= read -r -d '' f; do
      files+=("$f")
    done < <(find "$new_data_dir/pg_upgrade_output.d" -type f -print0 2>/dev/null)
  fi
  [ "${#files[@]}" -gt 0 ] || return 1

  local libs
  libs=$(cat "${files[@]}" 2>/dev/null | \
    grep -oE '[A-Za-z0-9_.$/"-]+ must be loaded via shared_preload_libraries' | \
    sed 's/ must be loaded via shared_preload_libraries$//' || true)
  libs=$(normalize_library_list "$(echo "$libs" | paste -sd, -)")

  [ -n "$libs" ] || return 1
  echo "$libs"
}

run_post_upgrade_tasks() {
  local data_dir="$1"
  local bin_path="$2"
  local sql_files="$3"

  up_log "Starting temporary PostgreSQL server to run post-upgrade tasks..."

  export PGPASSWORD="${PGPASSWORD:-$POSTGRES_PASSWORD}"
  export PGDATA="$data_dir"

  # Start temporary server with the correct PostgreSQL version
  local original_path="$PATH"
  export PATH="$bin_path:$PATH"
  up_log "Using pg_ctl from [$(which pg_ctl)]"
  docker_temp_server_start postgres

  # pg_upgrade keeps each database's datcollversion from the old cluster, and it is left as is.
  # A collation change is a property of the image that runs the database, not of the upgrade:
  # refreshing here would stamp this image's glibc version, which is wrong whenever the runtime
  # image uses a different glibc (e.g. Immich on bookworm), and refreshing without a REINDEX
  # only hides the warning about indexes that may be out of order.
  # A mismatch is only reported, for reference.
  up_log "Checking collation versions (upgrade image glibc [$(ldd --version 2>/dev/null | head -n 1 | awk '{print $NF}')])..."
  psql --username "$POSTGRES_USER" --dbname postgres --tuples-only --no-align --field-separator='|' --command \
    "SELECT datname, coalesce(datcollversion, ''), coalesce(pg_database_collation_actual_version(oid), '') FROM pg_database WHERE datallowconn;" |
    while IFS='|' read -r dbname recorded actual; do
      [ -n "$dbname" ] || continue
      if [ "$recorded" = "$actual" ]; then
        up_log "Database [$dbname] collation version [$recorded] matches this image"
      else
        up_log "NOTE: Database [$dbname] keeps collation version [$recorded] from the old cluster (this image provides [$actual])"
        up_log "      Expected when the database runs on a different glibc than this image, nothing was changed."
      fi
    done

  # Run each SQL file if any were generated
  if [ -n "$sql_files" ]; then
    up_log "Found post-upgrade SQL scripts generated by pg_upgrade:"
    echo "$sql_files" | while read -r sql_file; do
      up_log "  - $sql_file"
    done

    echo "$sql_files" | while read -r sql_file; do
      if [ -f "$sql_file" ]; then
        up_log "Executing $sql_file..."
        if psql --username "$POSTGRES_USER" --dbname postgres --file "$sql_file"; then
          up_log "Successfully executed $sql_file"
          # Delete the script after successful execution
          rm -f "$sql_file"
          up_log "Deleted $sql_file after successful execution"
        else
          up_log "WARNING: Failed to execute $sql_file (keeping file for manual review)"
        fi
      fi
    done
  else
    up_log "No post-upgrade SQL scripts generated by pg_upgrade"
  fi

  # Stop temporary server
  docker_temp_server_stop
  export PATH="$original_path"
  unset PGPASSWORD

  up_log "Post-upgrade tasks completed"
  return 0
}

check_same_filesystem() {
  local old_location="$1"
  local new_location="$2"

  if [ "$(stat -c '%d' "$old_location")" != "$(stat -c '%d' "$new_location")" ]; then
    log "ERROR: Old location [$old_location] and new location [$new_location] are on different filesystems."
    return 1
  fi
  return 0
}

check_writable() {
  local path=$1
  if [ ! -w "$path" ]; then
    log "ERROR: Not writable path [$path]"
    return 1
  fi

  return 0
}

check_dir_owner_match() {
  local base_dir_owner
  local container_user
  base_dir_owner=$(stat -c '%u' "$1")
  container_user=$(id -u)
  if [ "$base_dir_owner" != "$container_user" ]; then
    log "ERROR: Base directory owner [$base_dir_owner] does not match container user [$container_user]"
    return 1
  fi
  return 0
}

# TODO: Remove once postgres 17 is removed from Apps
# Check if data exists in old structure and needs migration
detect_old_data_location() {
  if [ -f "$BASE_DIR/PG_VERSION" ]; then
    echo "$BASE_DIR"
    return 0
  fi
  return 1
}

# TODO: Remove once postgres 17 is removed from Apps
# Migrate from old directory structure to new versioned structure
migrate_directory_structure() {
  local old_location="$1"
  local old_version
  old_version=$(cat "$old_location/PG_VERSION")

  local new_location="$BASE_DIR/$old_version/docker"

  dm_log "Detected data in old location: [$old_location]"
  dm_log "Migrating to new structure: [$new_location]"

  if [ -d "$new_location" ] && [ "$(ls -A "$new_location")" ]; then
    dm_log "ERROR: Target location [$new_location] already exists and is not empty."
    return 1
  fi

  # Create parent directory
  if ! mkdir -p "$new_location"; then
    dm_log "ERROR: Failed to create parent directory [$new_location]"
    return 1
  fi

  # Ensure both locations are on the same filesystem
  check_same_filesystem "$old_location" "$new_location" || return 1

  # Use rsync to copy everything, preserving permissions
  local data_size
  data_size=$(get_data_size "$old_location")
  dm_log "Moving data from [$old_location] to [$new_location] with rsync (${data_size})"
  dm_log "This may take a while depending on database size..."
  # Use rsync to copy everything (including empty directories), except the newly created version directory
  # --archive preserves permissions, --remove-source-files deletes files after copy
  rsync --archive --remove-source-files --exclude="/$old_version" "$old_location/" "$new_location/" || return 1

  dm_log "Cleaning up empty directories from [$old_location]"
  # Recursively delete empty directories, but exclude all versioned directories (numeric names)
  # This handles cases like base/, pg_wal/, etc. that are now empty after rsync
  find "$old_location" -mindepth 1 -type d -empty \
    ! -path "$old_location/[0-9]*" \
    ! -path "$old_location/[0-9]*/*" \
    -delete 2>/dev/null || true

  dm_log "Migration complete. Data now at: [$new_location]"
  return 0
}

# Perform the upgrade
perform_upgrade() {
  local old_data_dir="$1"
  local old_version="$2"
  local new_version="$3"

  up_log "Starting upgrade from PostgreSQL [$old_version] to [$new_version]"

  local old_bin_path
  old_bin_path=$(get_bin_path "$old_version")
  local new_bin_path
  new_bin_path=$(get_bin_path "$new_version")

  empty_line

  # Verify binaries exist
  if [ ! -f "$old_bin_path/pg_upgrade" ]; then
    up_log "ERROR: Old PostgreSQL [$old_version] binaries not found at [$old_bin_path]"
    return 1
  fi

  if [ ! -f "$new_bin_path/pg_upgrade" ]; then
    up_log "ERROR: New PostgreSQL [$new_version] binaries not found at [$new_bin_path]"
    return 1
  fi

  empty_line

  local new_data_dir="$BASE_DIR/$new_version/docker"
  # The new cluster is built here and only renamed to [$new_data_dir] once everything succeeded.
  # An interrupted run (container killed, OOM, reboot) can never leave a half-built cluster
  # at [$new_data_dir], which the next run would take as a completed upgrade.
  local staged_data_dir="$new_data_dir.tmp"

  if [ -d "$new_data_dir" ]; then
    up_log "ERROR: Directory [$new_data_dir] already exists."
    return 1
  fi

  if [ -e "$staged_data_dir" ]; then
    up_log "Removing leftover staging directory [$staged_data_dir] from an interrupted upgrade"
    if ! rm -rf "${staged_data_dir:?}"; then
      up_log "ERROR: Failed to remove leftover staging directory [$staged_data_dir]"
      return 1
    fi
  fi

  # Left behind when the container was killed. Nothing can be running here (the
  # database container waits for this one), and pg_upgrade refuses to run while it exists.
  if [ -f "$old_data_dir/postmaster.pid" ]; then
    up_log "Removing stale [$old_data_dir/postmaster.pid]"
    rm -f "$old_data_dir/postmaster.pid"
  fi

  # pg_upgrade refuses a cluster that was not shut down cleanly (e.g. the container was killed).
  # Starting it once with its own binaries runs crash recovery, stopping it leaves it clean.
  local cluster_state
  cluster_state=$(LC_ALL=C "$old_bin_path"/pg_controldata --pgdata="$old_data_dir" | sed -n 's/^Database cluster state: *//p')
  if [ "$cluster_state" != "shut down" ]; then
    up_log "Old cluster was not shut down cleanly (state: [$cluster_state]), running crash recovery"
    local recovery_log="/tmp/old-cluster-recovery.log"
    if ! "$old_bin_path"/pg_ctl --pgdata="$old_data_dir" --wait --timeout=3600 --log="$recovery_log" \
      -o "-c listen_addresses='' -k /var/run/postgresql" start; then
      up_log "ERROR: Old cluster failed to start for crash recovery"
      cat "$recovery_log" >&2 || true
      return 1
    fi
    if ! "$old_bin_path"/pg_ctl --pgdata="$old_data_dir" --wait --timeout=3600 --mode=fast stop; then
      up_log "ERROR: Old cluster failed to stop after crash recovery"
      return 1
    fi
    up_log "Crash recovery complete"
  fi

  # Initialize new data directory
  up_log "Initializing new data directory: $staged_data_dir"
  if ! mkdir -p "$staged_data_dir" ; then
    up_log "ERROR: Failed to create new data directory [$staged_data_dir]"
    return 1
  fi

  export PGUSER="$POSTGRES_USER"
  export PGDATA="$staged_data_dir"

  # pg_upgrade requires the new cluster's checksum setting to match the old one.
  # pg_controldata reads it from the control file, without scanning the data files.
  local checksum_version
  checksum_version=$(LC_ALL=C "$old_bin_path"/pg_controldata --pgdata="$old_data_dir" | sed -n 's/^Data page checksum version: *//p')
  if [ -z "$checksum_version" ]; then
    up_log "ERROR: Could not read the checksum setting of the old cluster [$old_data_dir]"
    return 1
  fi

  local old_checksums_enabled=false
  if [ "$checksum_version" != "0" ]; then
    old_checksums_enabled=true
    up_log "Old cluster has checksums enabled"
  else
    up_log "Old cluster has checksums disabled"
  fi

  # Add checksum flag to POSTGRES_INITDB_ARGS
  local original_initdb_args="${POSTGRES_INITDB_ARGS:-}"
  if [ "$old_checksums_enabled" = true ]; then
    # --data-checksums is available in all versions (since PostgreSQL 9.3)
    export POSTGRES_INITDB_ARGS="${original_initdb_args} --data-checksums"
  else
    # --no-data-checksums flag only exists in PostgreSQL 18+
    # For older versions, omitting the flag defaults to disabled checksums
    # TODO: Remove once postgres 17 is removed from Apps
    if [ "$new_version" -gt 17 ]; then
      export POSTGRES_INITDB_ARGS="${original_initdb_args} --no-data-checksums"
    else
      export POSTGRES_INITDB_ARGS="${original_initdb_args}"
    fi
  fi

  up_log "Using docker_init_database_dir from upstream entrypoint with PostgreSQL [$new_version] binaries"
  empty_line
  # Temporarily prepend the target version's bin directory to PATH
  # This ensures docker_init_database_dir uses the correct version's initdb
  local original_path="$PATH"
  export PATH="$new_bin_path:$PATH"
  up_log "Using initdb from [$(which initdb)]"
  # pg_upgrade syncs the new cluster itself
  docker_init_database_dir --no-sync
  export PATH="$original_path"
  empty_line

  # Restore original POSTGRES_INITDB_ARGS
  export POSTGRES_INITDB_ARGS="$original_initdb_args"

  # docker_init_database_dir returns 0 even when initdb fails, and initdb removes what it created
  if [ ! -f "$staged_data_dir/PG_VERSION" ]; then
    up_log "ERROR: Failed to initialize the new cluster at [$staged_data_dir]"
    return 1
  fi

  # Build base pg_upgrade command (shared by check and actual upgrade)
  # --copy-file-range leaves the old cluster untouched, so it stays usable as the rollback,
  # and a failed or interrupted upgrade can simply be retried from it.
  # On ZFS with block cloning the copy shares blocks with the old cluster, so it takes
  # neither the time nor the space of a full copy.
  local pg_upgrade_base_cmd=(
    "$new_bin_path"/pg_upgrade
    --old-bindir="$old_bin_path"
    --new-bindir="$new_bin_path"
    --old-datadir="$old_data_dir"
    --new-datadir="$staged_data_dir"
    --socketdir=/var/run/postgresql
    --copy-file-range
  )

  # Compatibility check
  # Libraries that must be preloaded are detected from the errors and the check is retried,
  # as fixing one can reveal the next. PG_UPGRADE_PRELOAD_LIBRARIES seeds the list for cases
  # detection does not cover.
  # Passing shared_preload_libraries overrides the old cluster's own setting, so that is merged in.
  local old_preload_libs
  old_preload_libs=$(get_old_preload_libraries "$old_data_dir")
  local preload_libs
  preload_libs=$(normalize_library_list "${PG_UPGRADE_PRELOAD_LIBRARIES:-}")
  if [ -n "$preload_libs" ]; then
    up_log "Preloading libraries from PG_UPGRADE_PRELOAD_LIBRARIES: [$preload_libs]"
    preload_libs=$(normalize_library_list "$old_preload_libs,$preload_libs")
  fi

  local check_log="/tmp/pg_upgrade_check.log"
  local check_failed=true
  local pg_upgrade_opts=""
  local attempt max_attempts=5
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    local check_cmd=("${pg_upgrade_base_cmd[@]}" --check)
    pg_upgrade_opts=""
    if [ -n "$preload_libs" ]; then
      pg_upgrade_opts="-c shared_preload_libraries='$preload_libs'"
      check_cmd+=(--old-options "$pg_upgrade_opts" --new-options "$pg_upgrade_opts")
      up_log "Running compatibility check (attempt $attempt) with shared_preload_libraries [$preload_libs]..."
    else
      up_log "Running compatibility check (attempt $attempt)..."
    fi

    if "${check_cmd[@]}" 2>&1 | tee "$check_log"; then
      check_failed=false
      break
    fi

    local detected_libs
    if ! detected_libs=$(detect_preload_libraries "$staged_data_dir" "$check_log"); then
      up_log "No shared_preload_libraries requirements detected in the check output"
      break
    fi

    local merged_libs
    merged_libs=$(normalize_library_list "$old_preload_libs,$preload_libs,$detected_libs")
    if [ "$merged_libs" = "$preload_libs" ]; then
      up_log "Detected libraries [$detected_libs] are already preloaded, not retrying"
      break
    fi
    up_log "Detected libraries requiring shared_preload_libraries: [$detected_libs]"
    preload_libs="$merged_libs"
  done
  rm -f "$check_log"

  # Handle final check result
  if [ "$check_failed" = true ]; then
    up_log "ERROR: Compatibility check failed"
    local output_dir="$staged_data_dir/pg_upgrade_output.d"
    up_log "Compatibility check output (RAW OUTPUT):"
    up_log "------------------------------------------"
    if compgen -G "$output_dir"/* > /dev/null; then
      while IFS= read -r line; do
        up_log "$line"
      done < <(find "$output_dir" -type f -exec cat {} + 2>/dev/null || true)
    else
      up_log "No compatibility check output files found in [$output_dir]"
    fi
    up_log "------------------------------------------"
    up_log "Cleaning up staging directory [$staged_data_dir]"
    if ! rm -rf "${staged_data_dir:?}"; then
      up_log "WARNING: Failed to remove staging directory [$staged_data_dir] after failed compatibility check"
    fi
    return 1
  fi

  up_log "Compatibility check passed"

  # Create and change to a dedicated directory for pg_upgrade output files
  # Cleared first, so SQL scripts from an interrupted run are not picked up
  local upgrade_work_dir="$BASE_DIR/pg_upgrade_work"
  if ! rm -rf "${upgrade_work_dir:?}" || ! mkdir -p "$upgrade_work_dir"; then
    up_log "ERROR: Failed to create pg_upgrade work directory [$upgrade_work_dir]"
    return 1
  fi
  if ! cd "$upgrade_work_dir"; then
    up_log "ERROR: Failed to change to pg_upgrade work directory [$upgrade_work_dir]"
    return 1
  fi

  # Perform actual upgrade
  up_log "Performing upgrade..."
  up_log "SQL scripts will be created in: $upgrade_work_dir"

  # Build upgrade command with optional preload library options
  local upgrade_cmd=("${pg_upgrade_base_cmd[@]}")
  if [ -n "$pg_upgrade_opts" ]; then
    up_log "Using shared_preload_libraries options: $pg_upgrade_opts"
    upgrade_cmd+=(--old-options "$pg_upgrade_opts" --new-options "$pg_upgrade_opts")
  fi

  if ! "${upgrade_cmd[@]}"; then
    up_log "ERROR: Upgrade failed"
    up_log "Cleaning up staging directory [$staged_data_dir]"
    if ! rm -rf "${staged_data_dir:?}"; then
      up_log "WARNING: Failed to remove staging directory [$staged_data_dir] after failed upgrade"
    fi
    return 1
  fi

  up_log "Upgrade completed successfully"

  # Find SQL files generated by pg_upgrade in the work directory
  local sql_files
  sql_files=$(find . -maxdepth 1 -name "*.sql" -type f 2>/dev/null || true)

  # Run post-upgrade SQL scripts if any were generated
  if ! run_post_upgrade_tasks "$staged_data_dir" "$new_bin_path" "$sql_files"; then
    up_log "ERROR: Post-upgrade tasks failed"
    return 1
  fi

  # Copy pg_hba.conf (authentication rules - safe to copy between versions)
  # After the transfer, so the old rules cannot lock pg_upgrade out of the new cluster
  if [ -f "$old_data_dir/pg_hba.conf" ]; then
    if ! cp "$old_data_dir/pg_hba.conf" "$staged_data_dir/pg_hba.conf"; then
      up_log "ERROR: Failed to copy [$old_data_dir/pg_hba.conf] to [$staged_data_dir/pg_hba.conf]"
      return 1
    fi
    up_log "Copied [$old_data_dir/pg_hba.conf] to [$staged_data_dir/pg_hba.conf]"
  fi

  # TODO: Remove once postgres 17 is removed from Apps
  # Migrate timezones in the new database directory
  # initdb used the TZ to set the timezone of the new DB
  if ! migrate_timezones "$staged_data_dir"; then
    up_log "ERROR: Timezone migration failed"
    return 1
  fi

  # Note: postgresql.conf is NOT copied automatically as it may contain
  # version-specific settings. Review and merge manually if needed.
  if [ -f "$old_data_dir/postgresql.conf" ]; then
    up_log "NOTE: Old postgresql.conf available at $old_data_dir/postgresql.conf"
    up_log "      Review and merge settings manually if needed. (Only if you made custom changes)"
  fi

  up_log "Committing the new cluster [$staged_data_dir] -> [$new_data_dir]"
  if ! mv -T "$staged_data_dir" "$new_data_dir"; then
    up_log "ERROR: Failed to move [$staged_data_dir] to [$new_data_dir]"
    return 1
  fi

  up_log "Upgrade process complete"
  up_log "New data location at [$new_data_dir]"

  local old_backup_dir
  if old_backup_dir=$(archive_cluster "$old_data_dir"); then
    up_log "The old cluster is kept unchanged at [$old_backup_dir]"
    up_log "      To roll back, delete [$new_data_dir] and rename [$old_backup_dir] back to [$old_data_dir]."
  else
    up_log "WARNING: Failed to archive the old cluster, it is kept unchanged at [$old_data_dir]"
    up_log "      To roll back, delete [$new_data_dir]."
  fi
  up_log "      It shares its blocks with the new cluster at first, but takes more space as the new one changes."
  up_log "      Once you have verified the upgrade, it can be safely deleted."
  return 0
}

# Renames a cluster directory to <dir>.bak (<dir>.bak-<timestamp> if that is taken)
# Prints the new path
archive_cluster() {
  local cluster_dir="$1"
  local backup_dir="$cluster_dir.bak"

  if [ -e "$backup_dir" ]; then
    backup_dir="$cluster_dir.bak-$(date +%Y%m%d%H%M%S)"
  fi

  mv -T "$cluster_dir" "$backup_dir" || return 1
  echo "$backup_dir"
}

# Archives every cluster older than the given version from <major>/docker to <major>/docker.bak
# Images that look for a cluster in /var/lib/postgresql/*/docker (immich-app/immich#33427)
# would otherwise pick an older one. A cluster upgraded with --link (before copy mode) is unusable
# anyway; one upgraded with --copy-file-range stays intact as the rollback.
archive_old_clusters() {
  local current_version="$1"
  local version_dir version backup_dir

  for version_dir in "$BASE_DIR"/*/docker; do
    [ -f "$version_dir/PG_VERSION" ] || continue
    version=$(cat "$version_dir/PG_VERSION")
    [[ "$version" =~ ^[0-9]+$ ]] || continue
    [ "$version" -lt "$current_version" ] || continue

    if backup_dir=$(archive_cluster "$version_dir"); then
      log "Archived old PostgreSQL [$version] cluster [$version_dir] -> [$backup_dir]"
    else
      log "WARNING: Failed to archive old PostgreSQL [$version] cluster [$version_dir]"
    fi
  done
}

log "Starting entrypoint with migration and upgrade handling"

setup_nss_wrapper || exit 1

if [ -z "$TARGET_VERSION" ]; then
  log "ERROR: TARGET_VERSION is not set"
  exit 1
fi

correct_pg_data="$BASE_DIR/$TARGET_VERSION/docker"
if [ "$PGDATA" != "$correct_pg_data" ]; then
  log "ERROR: PGDATA is not set to the correct location [$PGDATA != $correct_pg_data]"
  exit 1
fi

check_writable "$BASE_DIR" || exit 1
check_writable "/var/run/postgresql" || exit 1
check_dir_owner_match "$BASE_DIR" || exit 1

target_version_dir="$BASE_DIR/$TARGET_VERSION/docker"
if [ -d "$target_version_dir" ] && [ "$(ls -A "$target_version_dir" 2>/dev/null)" ]; then
  # Directory exists and is not empty - check if it's a valid completed upgrade
  if [ ! -f "$target_version_dir/PG_VERSION" ]; then
    log "ERROR: Target version directory [$target_version_dir] already exists and is not empty, but PG_VERSION file not found."
    log "This may indicate a partial/failed upgrade. Please investigate and remove/rename the existing directory."
    exit 1
  fi

  existing_version=$(cat "$target_version_dir/PG_VERSION")
  if [ "$existing_version" != "$TARGET_VERSION" ]; then
    log "ERROR: Target version directory [$target_version_dir] exists with wrong version [$existing_version], expected [$TARGET_VERSION]."
    log "Cannot proceed with upgrade. Please investigate and remove/rename the existing directory."
    exit 1
  fi

  log "Target version directory already exists with correct version [$TARGET_VERSION]. Upgrade already completed."
  # Installs upgraded before old clusters were archived still have them next to the current one
  archive_old_clusters "$TARGET_VERSION"
  log "Exiting successfully."
  exit 0
fi

# TODO: Remove once postgres 17 is removed from Apps
# Check if we need to do directory migration first
if old_location=$(detect_old_data_location); then
  log "Old directory structure detected, performing migration"
  if ! migrate_directory_structure "$old_location"; then
    log "ERROR: Migration failed"
    exit 1
  fi
else
  log "No migration needed from old data location."
fi

# Now check for version-specific directories and find the HIGHEST version
found_version=""
found_data_dir=""
highest_version=0
checked_count=0
for version_dir in "$BASE_DIR"/*/docker; do
  # Skip if glob didn't match any directories
  [ -e "$version_dir" ] || continue

  checked_count=$((checked_count + 1))
  log "Checking directory [$version_dir]"

  if [ -f "$version_dir/PG_VERSION" ]; then
    this_version=$(cat "$version_dir/PG_VERSION")
    log "  - Found database: PostgreSQL [$this_version]"

    # Track the highest version found
    if [ "$this_version" -gt "$highest_version" ]; then
      highest_version="$this_version"
      found_version="$this_version"
      found_data_dir="$version_dir"
    fi
  else
    log "  - No PG_VERSION file found"
  fi
done

# Check if we found any database
if [ -z "$found_version" ]; then
  if [ "$checked_count" -eq 0 ]; then
    log "No version directories found in [$BASE_DIR/*/docker] pattern."
  else
    log "Checked [$checked_count] directories but found no valid PostgreSQL databases."
  fi
  log "Assuming this is a fresh install."
  exit 0
fi

log "Using highest version found: PostgreSQL [$found_version] at [$found_data_dir]"

# Use the found data directory
DATA_DIR="$found_data_dir"

# TODO: Remove once postgres 17 is removed from Apps
# Migrate timezones before checking versions
if ! migrate_timezones "$DATA_DIR"; then
  log "ERROR: Timezone migration failed"
  exit 1
fi

OLD_VERSION=$(cat "$DATA_DIR/PG_VERSION")
log "Current version: $OLD_VERSION"
log "Target version: $TARGET_VERSION"

# Don't do anything if we're already at the target version.
if [ "$OLD_VERSION" -eq "$TARGET_VERSION" ]; then
  log "Already at target version $TARGET_VERSION"
  exit 0
fi

# Fail if we're downgrading.
if [ "$OLD_VERSION" -gt "$TARGET_VERSION" ]; then
  log "Cannot downgrade from $OLD_VERSION to $TARGET_VERSION"
  exit 1
fi

if ! perform_upgrade "$DATA_DIR" "$OLD_VERSION" "$TARGET_VERSION"; then
  log "ERROR: Upgrade failed"
  exit 1
fi

# Any other clusters older than the one just upgraded
archive_old_clusters "$TARGET_VERSION"

log "Upgrade complete. New database available at [$BASE_DIR/$TARGET_VERSION/docker]"
log "Done."
