# Must be the last release before the major that apps upgrade to.
# e.g. MongoDB 9 only opens data that 8.3 (or 8.0) left fully upgraded.
FROM mongo:8.3.18@sha256:34be06c7f5c32c92e765027e9a06b6dd7765906e724a809e3e988155695bf236

COPY --chmod=755 upgrade.sh /upgrade.sh
