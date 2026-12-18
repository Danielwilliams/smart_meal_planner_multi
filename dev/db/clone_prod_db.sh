#!/usr/bin/env bash
# clone_prod_db.sh — copy the production database to a LOCAL, SCRUBBED dev database.
#
# Flow: pg_dump prod (read-only) → restore into <target>_staging on local Postgres →
#       run the app's scrub SQL + audit → only if the audit passes, replace <target>.
# The raw dump lives in a private temp dir and is deleted on exit, success or not.
#
# Usage:
#   dev/db/clone_prod_db.sh [--yes]
#
# Inputs (never written to disk or printed by this script):
#   PROD_DATABASE_URL        prod connection string (Railway *public* URL), or
#   PROD_DATABASE_URL_FILE   path to a chmod-600 file containing it, or
#                            neither → you are prompted (input hidden)
#   KEEP_EMAIL               the account to keep intact (prompted if unset)
#
# Per-app settings come from clone.conf next to this script.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/clone.conf"          # APP_NAME, TARGET_DB, SCRUB_FILE
STAGING_DB="${TARGET_DB}_staging"
ASSUME_YES=0
[[ "${1:-}" == "--yes" ]] && ASSUME_YES=1

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo "==> $*"; }

# ── Prod URL ──────────────────────────────────────────────────────────────────────
if [[ -z "${PROD_DATABASE_URL:-}" && -n "${PROD_DATABASE_URL_FILE:-}" ]]; then
    [[ -r "$PROD_DATABASE_URL_FILE" ]] || die "cannot read $PROD_DATABASE_URL_FILE"
    PROD_DATABASE_URL="$(tr -d '[:space:]' < "$PROD_DATABASE_URL_FILE")"
fi
if [[ -z "${PROD_DATABASE_URL:-}" ]]; then
    read -rsp "Production DATABASE_URL for $APP_NAME (hidden): " PROD_DATABASE_URL; echo
fi
[[ -n "$PROD_DATABASE_URL" ]] || die "no production URL given"
# SQLAlchemy-style schemes → libpq
PROD_DATABASE_URL="$(sed -E 's#^postgres(ql)?(\+[a-z0-9]+)?://#postgresql://#' <<<"$PROD_DATABASE_URL")"
if grep -q 'railway\.internal' <<<"$PROD_DATABASE_URL"; then
    die "that is Railway's private URL — use DATABASE_PUBLIC_URL (the *.proxy.rlwy.net one)"
fi
export PGCONNECT_TIMEOUT=15

# ── Keep-email ────────────────────────────────────────────────────────────────────
if [[ -z "${KEEP_EMAIL:-}" ]]; then
    read -rp "Email of the account to keep intact: " KEEP_EMAIL
fi
[[ "$KEEP_EMAIL" == *@* ]] || die "KEEP_EMAIL looks invalid"

# ── Local server ──────────────────────────────────────────────────────────────────
# Local commands must never inherit remote PG* settings.
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSERVICE
LOCAL_PORT="${LOCAL_PGPORT:-5432}"
pg_isready -q -p "$LOCAL_PORT" || die "local Postgres is not accepting connections on port $LOCAL_PORT"
local_major="$(psql -p "$LOCAL_PORT" -d postgres -Atc 'show server_version_num')"
local_major=$(( local_major / 10000 ))

# ── Prod version → matching client tools ─────────────────────────────────────────
say "Connecting to $APP_NAME production (read-only)…"
prod_ver="$(psql "$PROD_DATABASE_URL" -Atc 'show server_version_num')" || die "could not connect to prod"
prod_major=$(( prod_ver / 10000 ))
prod_size="$(psql "$PROD_DATABASE_URL" -Atc 'select pg_size_pretty(pg_database_size(current_database()))')"
say "Prod: PostgreSQL $prod_major, size $prod_size. Local: PostgreSQL $local_major (port $LOCAL_PORT)."

if (( prod_major > local_major )); then
    die "prod is PG $prod_major but local is PG $local_major. Start a PG $prod_major server, e.g.:
    brew services start postgresql@$prod_major   (then set LOCAL_PGPORT if it is not 5432)"
fi
BIN="/opt/homebrew/opt/postgresql@${local_major}/bin"
[[ -x "$BIN/pg_dump" ]] || BIN="$(dirname "$(command -v pg_dump)")"
dump_major="$("$BIN/pg_dump" --version | grep -oE '[0-9]+' | head -1)"
(( dump_major >= prod_major )) || die "pg_dump $dump_major is older than prod $prod_major"

# ── Confirm overwrite ─────────────────────────────────────────────────────────────
if psql -p "$LOCAL_PORT" -d postgres -Atc "select 1 from pg_database where datname='$TARGET_DB'" | grep -q 1; then
    if (( ! ASSUME_YES )); then
        read -rp "Local database '$TARGET_DB' exists and will be REPLACED. Continue? [y/N] " ans
        [[ "$ans" =~ ^[Yy]$ ]] || die "aborted"
    fi
fi

# ── Dump (private temp dir, always removed) ───────────────────────────────────────
WORK="$(mktemp -d "${TMPDIR:-/tmp}/devclone.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
DUMP="$WORK/prod.dump"

say "Dumping prod (this holds a read-only snapshot transaction on prod)…"
"$BIN/pg_dump" --format=custom --no-owner --no-acl --dbname="$PROD_DATABASE_URL" --file="$DUMP"
unset PROD_DATABASE_URL
say "Dump complete ($(du -h "$DUMP" | cut -f1))."

# ── Restore into staging ──────────────────────────────────────────────────────────
say "Restoring into local ${STAGING_DB}…"
"$BIN/dropdb" -p "$LOCAL_PORT" --if-exists --force "$STAGING_DB"
"$BIN/createdb" -p "$LOCAL_PORT" "$STAGING_DB"
restore_log="$WORK/restore.log"
if ! "$BIN/pg_restore" -p "$LOCAL_PORT" --no-owner --no-acl --dbname="$STAGING_DB" "$DUMP" 2>"$restore_log"; then
    # pg_restore exits non-zero on ANY error. Extension/comment errors (e.g. "must be owner of
    # extension plpgsql") are harmless; anything else means the copy is incomplete — stop.
    if grep 'pg_restore: error:' "$restore_log" | grep -viqE 'extension|comment on'; then
        cat "$restore_log" >&2
        die "restore had errors — staging DB left as $STAGING_DB for inspection (raw prod data! drop it when done)"
    fi
    say "Restore finished with only extension/comment warnings:"; sed 's/^/    /' "$restore_log"
fi
rm -f "$DUMP"

# ── Scrub + audit ─────────────────────────────────────────────────────────────────
say "Scrubbing…"
if ! psql -p "$LOCAL_PORT" -v ON_ERROR_STOP=1 -v keep_email="$KEEP_EMAIL" \
        -d "$STAGING_DB" -f "$HERE/$SCRUB_FILE"; then
    "$BIN/dropdb" -p "$LOCAL_PORT" --if-exists --force "$STAGING_DB"
    die "scrub/audit failed — staging database dropped; nothing was replaced"
fi

# ── Promote ───────────────────────────────────────────────────────────────────────
"$BIN/dropdb" -p "$LOCAL_PORT" --if-exists --force "$TARGET_DB"
psql -p "$LOCAL_PORT" -d postgres -qc "ALTER DATABASE \"$STAGING_DB\" RENAME TO \"$TARGET_DB\""
say "Done. Scrubbed copy of $APP_NAME prod is at local database '$TARGET_DB'."
say "Log in as $KEEP_EMAIL, or as any dev+…@example.com user with your own password."
