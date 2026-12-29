# Each stage must stay on its release, upgrade.sh depends on them.
# 8.0 is the only release that can upgrade data from MongoDB 7.
FROM mongo:8.3.18@sha256:34be06c7f5c32c92e765027e9a06b6dd7765906e724a809e3e988155695bf236 AS mongo-8.0
# 8.3 is the last release before MongoDB 9.
FROM mongo:8.3.18@sha256:34be06c7f5c32c92e765027e9a06b6dd7765906e724a809e3e988155695bf236 AS mongo-8.3

# Provides mongosh and the libraries, its own mongod is not used
FROM mongo-8.3

COPY --from=mongo-8.0 /usr/bin/mongod /usr/local/bin/mongod-8.0
COPY --from=mongo-8.3 /usr/bin/mongod /usr/local/bin/mongod-8.3

# Fail the build if a stage gets bumped to another release
RUN set -eux; \
  for version in 8.0 8.3; do \
    "mongod-$version" --version | grep -F "db version v$version."; \
  done

COPY --chmod=755 upgrade.sh /upgrade.sh
