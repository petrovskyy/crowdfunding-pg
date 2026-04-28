#!/usr/bin/env sh
# gen-userlist.sh — generate /etc/pgbouncer/userlist.txt with md5-hashed entries.
#
# pgbouncer's md5 format is: "md5" || md5(password || username).
# We do this in an init container at startup so the userlist isn't checked in
# (and is trivially regenerated if creds change).
#
# Reads PGSKIP_DB_USER/PASS and PGBOUNCER_ADMIN_USER/PASS from env.

set -eu

OUT="${USERLIST_PATH:-/etc/pgbouncer/userlist.txt}"

PGSKIP_DB_USER="${PGSKIP_DB_USER:-pgskip}"
PGSKIP_DB_PASS="${PGSKIP_DB_PASS:-pgskip}"
PGBOUNCER_ADMIN_USER="${PGBOUNCER_ADMIN_USER:-pgbouncer}"
PGBOUNCER_ADMIN_PASS="${PGBOUNCER_ADMIN_PASS:-pgbouncer}"

hash_md5() {
    # md5(password || username) → 32 hex chars
    printf '%s' "${1}${2}" | md5sum | awk '{ print $1 }'
}

APP_HASH=$(hash_md5 "$PGSKIP_DB_PASS" "$PGSKIP_DB_USER")
ADMIN_HASH=$(hash_md5 "$PGBOUNCER_ADMIN_PASS" "$PGBOUNCER_ADMIN_USER")

mkdir -p "$(dirname "$OUT")"
cat > "$OUT" <<EOF
"$PGSKIP_DB_USER" "md5${APP_HASH}"
"$PGBOUNCER_ADMIN_USER" "md5${ADMIN_HASH}"
EOF

chmod 0644 "$OUT"
echo "wrote $OUT:"
cat "$OUT"
