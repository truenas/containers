#!/bin/bash
set -euo pipefail

# Prepares existing data for the next MongoDB major, before its server starts.
#
# A new major only opens data with a recent enough featureCompatibilityVersion (FCV), and MongoDB
# never raises the FCV on its own. The new server cannot do it either, as it refuses to start.
# So the FCV is raised here, with an older release that can still open the data:
#   8.x -> 9: 8.3 raises it to 8.3
#   7   -> 8 or 9: 8.0 raises it to 8.0, which both 8.3 and 9 can open
#
# REPLICA_SET must be set to the name of the replica set, if the server runs with --replSet.
# Only sets with a single member are supported.

DATA_DIR="/data/db"
# Only reachable from inside this container
PORT=27017

log() {
  echo "[ix-mongo-upgrade] - [$(date +'%Y-%m-%d %H:%M:%S')] - $1" >&2
}

# Prints the version of the last server that opened the data, or nothing if it cannot be determined.
# Every server start creates a metrics file that begins with its uncompressed buildInfo. That happens
# after the FCV check, so a server that refused the data does not leave one.
get_last_version() {
  local file version
  while IFS= read -r file; do
    version=$(perl -0777 -ne \
      'print $1 if /\x03buildInfo\x00.{0,80}?\x02version\x00.{4}(\d+\.\d+\.\d+)/s' "$file")
    if [ -n "$version" ]; then
      echo "$version"
      return 0
    fi
  done < <(find "$DATA_DIR/diagnostic.data" -maxdepth 1 -type f -name 'metrics.2*' 2>/dev/null | LC_ALL=C sort -r)
}

run_js() {
  mongosh --quiet --norc --host 127.0.0.1 --port "$PORT" admin --eval "$1"
}

get_fcv() {
  run_js 'db.adminCommand({getParameter: 1, featureCompatibilityVersion: 1}).featureCompatibilityVersion.version'
}

stop_server() {
  kill -TERM "$server_pid" 2>/dev/null || true
  wait "$server_pid"
}

if [[ ! "${TARGET_VERSION:-}" =~ ^[0-9]+$ ]]; then
  log "ERROR: TARGET_VERSION must be a major version, got [${TARGET_VERSION:-}]"
  exit 1
fi

if [ ! -f "$DATA_DIR/WiredTiger.turtle" ]; then
  log "No existing data found, nothing to upgrade"
  exit 0
fi

last_version=$(get_last_version)
last_major="${last_version%%.*}"
log "Data was last used by MongoDB [${last_version:-unknown}], target is [$TARGET_VERSION]"

if [ -n "$last_version" ]; then
  if [ "$last_major" -eq "$TARGET_VERSION" ]; then
    log "Already on MongoDB [$TARGET_VERSION], nothing to upgrade"
    exit 0
  fi

  if [ "$last_major" -gt "$TARGET_VERSION" ]; then
    log "ERROR: Downgrading from MongoDB [$last_major] to [$TARGET_VERSION] is not supported"
    exit 1
  fi
fi

case "${last_major:-unknown}-$TARGET_VERSION" in
  7-8 | 7-9)
    server_bin="mongod-8.0"
    ;;
  8-9 | unknown-9)
    server_bin="mongod-8.3"
    ;;
  unknown-*)
    log "Cannot tell if the data needs an upgrade to MongoDB [$TARGET_VERSION], leaving it as is"
    exit 0
    ;;
  *)
    log "ERROR: Upgrading from MongoDB [$last_major] to [$TARGET_VERSION] is not supported"
    exit 1
    ;;
esac

server_version=$("$server_bin" --version | sed -n 's/^db version v//p')
server_fcv=$(cut -d. -f1,2 <<< "$server_version")

if [ ! -w "$DATA_DIR" ]; then
  log "ERROR: [$DATA_DIR] is not writable by [$(id -u):$(id -g)]"
  exit 1
fi

work_dir=$(mktemp -d)
server_log="$work_dir/mongod.log"
# HOME is the data directory in the upstream image, keep the shell's files out of it
export HOME="$work_dir"

# Starts the temporary server with the given extra arguments, and waits until it responds
start_server() {
  log "Starting a temporary MongoDB [$server_version]"
  # Runs without auth, but only listens on localhost.
  # Metrics are off, so that the data still counts as not upgraded if this gets interrupted.
  "$server_bin" \
    --dbpath "$DATA_DIR" \
    --bind_ip 127.0.0.1 \
    --port "$PORT" \
    --nounixsocket \
    --wiredTigerCacheSizeGB 0.25 \
    --setParameter diagnosticDataCollectionEnabled=false \
    "$@" \
    > "$server_log" 2>&1 &
  server_pid=$!
  trap 'log "Interrupted, stopping"; stop_server || true; exit 143' TERM INT

  until run_js 'db.adminCommand({ping: 1})' > /dev/null 2>&1; do
    if ! kill -0 "$server_pid" 2>/dev/null; then
      exit_code=0
      wait "$server_pid" || exit_code=$?

      # 62: The FCV of the data is not supported by this server.
      # If the last version is unknown, the data can already be on the target version.
      # If it is not, the target server refuses to start with the same error.
      if [ -z "$last_version" ] && [ "$exit_code" -eq 62 ]; then
        log "Data cannot be opened by MongoDB [$server_version], assuming it is already upgraded"
        exit 0
      fi

      tail -n 20 "$server_log" >&2
      log "ERROR: Temporary server exited with code [$exit_code]"
      exit 1
    fi
    sleep 0.5
  done
}

# Prints the number of stored replica set configs, 0 means that it was never initiated.
# Read from the data, as rs.status() also reports that while the server is still loading the config.
count_replica_set_configs() {
  run_js 'db.getMongo().setReadPref("secondaryPreferred");
    db.getSiblingDB("local").getCollection("system.replset").countDocuments()'
}

wait_for_primary() {
  local tries=0
  until [ "$(run_js 'db.hello().isWritablePrimary' 2>/dev/null)" = "true" ]; do
    tries=$((tries + 1))
    if [ "$tries" -ge 60 ]; then
      tail -n 20 "$server_log" >&2
      log "ERROR: Replica set [$REPLICA_SET] has no primary, its member's hostname must resolve to 127.0.0.1"
      stop_server || true
      exit 1
    fi
    sleep 0.5
  done
}

if [ -z "${REPLICA_SET:-}" ]; then
  start_server
else
  # After an unclean shutdown, the last writes are only in the oplog. A server without --replSet
  # does not apply them, which leaves them to the target server, and that can fail to start on them.
  start_server --replSet "$REPLICA_SET"

  if [ "$(count_replica_set_configs)" = "0" ]; then
    # Existing data that is about to become a replica set, it cannot have a primary yet
    log "Data is not part of a replica set yet"
    stop_server || true
    start_server
  else
    wait_for_primary
  fi
fi

current_fcv=$(get_fcv)
if [ "$current_fcv" = "$server_fcv" ]; then
  log "Feature compatibility version is already [$server_fcv]"
else
  log "Raising feature compatibility version from [$current_fcv] to [$server_fcv]"
  if ! run_js "db.adminCommand({setFeatureCompatibilityVersion: '$server_fcv', confirm: true})" >&2; then
    log "ERROR: Failed to raise the feature compatibility version"
    stop_server || true
    exit 1
  fi

  current_fcv=$(get_fcv)
  if [ "$current_fcv" != "$server_fcv" ]; then
    log "ERROR: Feature compatibility version is [$current_fcv], expected [$server_fcv]"
    stop_server || true
    exit 1
  fi
fi

if ! stop_server; then
  tail -n 20 "$server_log" >&2
  log "ERROR: Temporary server did not shut down cleanly"
  exit 1
fi

log "Data is ready for MongoDB [$TARGET_VERSION]"
