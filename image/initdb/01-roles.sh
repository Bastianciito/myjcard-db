#!/usr/bin/env bash
set -euo pipefail

read_secret() {
  local name="$1"
  local file_name="${1}_FILE"
  local value="${!name:-}"
  local file="${!file_name:-}"
  if [[ -n "$value" && -n "$file" ]]; then
    printf 'error: %s and %s are mutually exclusive\n' "$name" "$file_name" >&2
    return 1
  fi
  if [[ -n "$file" ]]; then
    if [[ ! -r "$file" ]]; then
      printf 'error: %s points to an unreadable file\n' "$file_name" >&2
      return 1
    fi
    value="$(<"$file")"
  fi
  if [[ -z "$value" ]]; then
    printf 'error: set %s or %s\n' "$name" "$file_name" >&2
    return 1
  fi
  printf '%s' "$value"
}

run_psql() {
  psql -X -q -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-myjcard}" "$@"
}

ensure_role() {
  local role="$1"
  local secret
  secret="$(read_secret "$2")"
  ROLE_PASSWORD="$secret" run_psql --set role="$role" <<'SQL'
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = 'panic';
SET pg_stat_statements.track = 'none';
SET pg_stat_statements.track_utility = off;
\getenv role_password ROLE_PASSWORD
SELECT format('CREATE ROLE %I', :'role')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role')
\gexec
ALTER ROLE :"role" WITH LOGIN INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE
  NOREPLICATION NOBYPASSRLS PASSWORD :'role_password';
SQL
}

ensure_role myjcard_owner MYJCARD_OWNER_PASSWORD
ensure_role myjcard_app MYJCARD_APP_PASSWORD
ensure_role myjcard_ro MYJCARD_RO_PASSWORD
ensure_role myjcard_backup MYJCARD_BACKUP_PASSWORD

run_psql <<'SQL'
GRANT pg_read_all_data TO myjcard_backup;
SQL
