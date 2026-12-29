# Each stage must stay on its release, upgrade.sh depends on them.
# 8.0 is the only release that can upgrade data from MongoDB 7.
FROM mongo:9.0.9@sha256:798193aa1672bb8afd04afd2d1cca5db88e9f2f4a269215e984fbb9ecebcdee5 AS mongo-8.0
# 8.3 is the last release before MongoDB 9.
FROM mongo:9.0.9@sha256:798193aa1672bb8afd04afd2d1cca5db88e9f2f4a269215e984fbb9ecebcdee5 AS mongo-8.3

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
