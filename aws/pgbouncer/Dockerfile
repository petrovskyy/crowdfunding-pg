# syntax=docker/dockerfile:1.6
# pgbouncer image for the AWS Phase 1 stack.
#
# Based on the same edoburu/pgbouncer:v1.23.1-p2 used in Phase 0 — the auth
# differences (SCRAM + auth_query vs static md5 userlist) are entirely in
# the pgbouncer.ini, not the binary.
#
# The image insists on running as a non-root postgres user (uid 70). We do
# not change that.

FROM edoburu/pgbouncer:v1.23.1-p2

# We ship a config template, not a final pgbouncer.ini. The Helm chart
# substitutes the real RDS host/port/auth_user values via a ConfigMap and
# mounts both files at runtime. The image entrypoint reads /etc/pgbouncer/
# pgbouncer.ini, so the chart writes there.

USER root
RUN mkdir -p /etc/pgbouncer && chown -R postgres:postgres /etc/pgbouncer
USER postgres

# No new entrypoint — base image starts pgbouncer with /etc/pgbouncer/pgbouncer.ini.
EXPOSE 6432

# Tag this image as pgskip-pgbouncer:<git-sha> when pushing to ECR.
