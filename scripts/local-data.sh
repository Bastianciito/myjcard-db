#!/usr/bin/env bash
set -euo pipefail

check_database=myjcard_backup_check
disposable=delete-local-data
partial=""
unpublished_checksum=""
check_database_in_use=""

fail() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

in_postgres() {
  docker compose -f compose.dev.yaml exec -T postgres bash -euo pipefail -c "$@"
}

as_superuser() {
  in_postgres 'PGOPTIONS="-c client_min_messages=warning" PGHOST=/var/run/postgresql PGUSER=postgres PGPASSWORD="$POSTGRES_PASSWORD" exec "$@"' _ "$@"
}

checksum_line() {
  if command -v shasum >/dev/null; then
    shasum -a 256
  else
    sha256sum
  fi <"$1" | awk -v name="$(basename "$2")" '{print $1 "  " name}'
}

drop_check_database() {
  as_superuser dropdb -w --if-exists --force "$check_database" </dev/null
}

discard_unfinished_backup() {
  local status=$?
  trap - EXIT
  if [[ -n "$check_database_in_use" ]] && ! drop_check_database; then
    printf 'warning: database %s was left behind; the next backup removes it\n' "$check_database" >&2
  fi
  [[ -z "$partial" ]] || rm -f "$partial"
  [[ -z "$unpublished_checksum" ]] || rm -f "$unpublished_checksum"
  if [[ $status != 0 ]]; then
    printf 'error: backup failed and saved no copy\n' >&2
  fi
  exit "$status"
}

backup() {
  local copy checksum
  copy="myjcard-$(date -u +%Y%m%dT%H%M%SZ).dump"
  umask 077
  set -o noclobber
  trap discard_unfinished_backup EXIT
  trap 'exit 130' HUP INT TERM
  [[ ! -e "$copy" && ! -e "$copy.sha256" ]] || fail "$copy already exists"
  : >"$copy.partial"
  partial="$copy.partial"
  in_postgres 'PGPASSWORD="$MYJCARD_BACKUP_PASSWORD" exec pg_dump -w -Fc -h /var/run/postgresql -U myjcard_backup -d myjcard' \
    </dev/null >>"$partial"
  checksum="$(checksum_line "$partial" "$copy")"
  check_database_in_use=yes
  drop_check_database
  as_superuser createdb -w -T template0 "$check_database" </dev/null
  as_superuser pg_restore -w --single-transaction --exit-on-error -d "$check_database" <"$partial"
  drop_check_database
  check_database_in_use=""
  [[ "$(checksum_line "$partial" "$copy")" == "$checksum" ]] || fail "$partial changed during the backup"
  printf '%s\n' "$checksum" >"$copy.sha256"
  unpublished_checksum="$copy.sha256"
  ln "$partial" "$copy"
  unpublished_checksum=""
  printf '%s\n' "$copy"
}

verify() {
  local copy="$1" saved
  [[ -f "$copy" ]] || fail "there is no copy named $copy"
  [[ -f "$copy.sha256" ]] || fail "$copy has no saved checksum, so it was not checked by just backup"
  saved="$(<"$copy.sha256")"
  [[ "$saved" =~ ^[0-9a-f]{64}\  && "$(checksum_line "$copy" "$copy")" == "$saved" ]] ||
    fail "$copy is not the copy that just backup checked"
}

restore() {
  verify "$1"
  as_superuser pg_restore -w --clean --if-exists --single-transaction --exit-on-error -d myjcard <"$1" ||
    fail "the restore failed and changed nothing"
}

allow_reset() {
  case "$1" in
    "") fail "nothing was deleted; run just reset COPY, or just reset $disposable if you do not need the local data" ;;
    "$disposable") ;;
    *) verify "$1" ;;
  esac
}

case "${1:-}" in
  backup) backup ;;
  restore) restore "${2:?usage: scripts/local-data.sh restore COPY}" ;;
  allow-reset) allow_reset "${2-}" ;;
  *) fail "usage: scripts/local-data.sh backup | restore COPY | allow-reset [COPY | $disposable]" ;;
esac
