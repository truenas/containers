FROM postgres:19.0-trixie@sha256:4ea94de574c17f0372722806c949757050fbb1cd7648410fe45d6bba275cc00e

RUN apt-get update
RUN apt-get install -y --no-install-recommends \
  rsync \
  wget \
  tzdata-legacy \
  ca-certificates \
  postgresql-16 \
  postgresql-17 \
  postgresql-18 \
  postgresql-17-postgis-3 \
  postgresql-18-postgis-3 \
  postgresql-19-postgis-3 \
  postgresql-17-pgvector \
  postgresql-18-pgvector \
  postgresql-19-pgvector \
  postgresql-17-cron \
  postgresql-18-cron \
  postgresql-19-cron \
  postgresql-17-pg-ivm \
  postgresql-18-pg-ivm \
  postgresql-19-pg-ivm

# pgcron is used by paradedb, and ossapps (splitpro)
# pgivm is used by paradedb

WORKDIR /tmp

# renovate: datasource=github-releases depName=pgsty/vchord
ENV VCHORD_VERSION=1.5.0

# Install VectorChord from GitHub releases
RUN set -eux; \
  ARCH=$(dpkg --print-architecture) && \
  for version in 18 19; do \
    wget -q "https://github.com/pgsty/vchord/releases/download/${VCHORD_VERSION}/postgresql-${version}-vchord_${VCHORD_VERSION}-1_${ARCH}.deb"; \
  done && \
  apt-get install -y --no-install-recommends ./postgresql-*-vchord_*.deb && \
  rm -f ./*.deb

# renovate: datasource=github-releases depName=paradedb/paradedb
ENV PARADEDB_VERSION=0.28.0

# Install ParadeDB pg_search extension from GitHub releases
RUN set -eux; \
  ARCH=$(dpkg --print-architecture) && \
  for version in 18 19; do \
    wget -q "https://github.com/paradedb/paradedb/releases/download/v${PARADEDB_VERSION}/postgresql-${version}-pg-search_${PARADEDB_VERSION}-1PARADEDB-trixie_${ARCH}.deb"; \
  done && \
  apt-get install -y --no-install-recommends ./postgresql-*-pg-search_*.deb && \
  rm -f ./*.deb

# Ensure listen_addresses is set to '*' for all PostgreSQL versions
# This matches the default behavior of the official PostgreSQL Docker images
# https://github.com/docker-library/postgres/blob/9c515320bc6aa1243585763eb1696118969ffef0/14/bookworm/Dockerfile#L179-L180
# The base image already does this for its own version, the versions installed above need it too.
# v16 is used by Asigra Enterprise app.
RUN set -eux; \
  for version in 16 17 18; do \
    sed -ri "s!^#?(listen_addresses)\s*=\s*\S+.*!\1 = '*'!" "/usr/share/postgresql/$version/postgresql.conf.sample"; \
    grep -F "listen_addresses = '*'" "/usr/share/postgresql/$version/postgresql.conf.sample"; \
  done

RUN apt-get autoremove -y
RUN apt-get autoclean -y
RUN rm -rf /var/lib/apt/lists/*

COPY upgrade.sh /upgrade.sh
RUN chmod 777 /upgrade.sh

WORKDIR /var/lib/postgresql
