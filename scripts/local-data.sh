#!/usr/bin/env bash
set -euo pipefail

check_database=myjcard_backup_check
disposable=delete-local-data
partial=""
unpublished_checksum=""
check_database_in_use=""
restore_target="dbname=myjcard application_name=myjcard_restore"
schema_before=""
connections_blocked=""
deletion_started=""
image_roles="'postgres', 'myjcard_owner', 'myjcard_app', 'myjcard_ro', 'myjcard_backup', 'myjcard_metrics'"
largest_wal_bytes=1073741824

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

query() {
  as_superuser psql -X -q -w -tA -v ON_ERROR_STOP=1 -d "$1" -c "$2" </dev/null
}

require_no_sessions() {
  local attempt sessions
  for attempt in 1 2 3 4 5; do
    sessions="$(query postgres "SELECT string_agg(DISTINCT usename, ', ') FROM pg_stat_activity
      WHERE datname = 'myjcard' AND backend_type = 'client backend'")"
    [[ -n "$sessions" ]] || return 0
    ((attempt == 5)) || sleep 1
  done
  fail "stop the API and any other client first; connected to myjcard: $sessions"
}

written_rows() {
  query postgres "SELECT tup_inserted + tup_updated + tup_deleted FROM pg_stat_database WHERE datname = 'myjcard'"
}

require_free_space() {
  local size free needed
  size="$(query postgres "SELECT pg_database_size('myjcard')")"
  free="$(in_postgres 'df --output=avail -B1 "$PGDATA" | tail -n 1' </dev/null)"
  needed=$((size + (size < largest_wal_bytes ? size : largest_wal_bytes) + 268435456))
  ((free >= needed)) ||
    fail "the trial restore needs $((needed / 1048576)) MB free in the database volume, which has $((free / 1048576)) MB"
}

require_restorable_elsewhere() {
  local roles
  roles="$(query postgres "SELECT string_agg(DISTINCT rolname, ', ') FROM pg_shdepend
    JOIN pg_roles ON pg_roles.oid = refobjid
    WHERE refclassid = 'pg_authid'::regclass AND rolname NOT IN ($image_roles)
      AND dbid = (SELECT oid FROM pg_database WHERE datname = '$check_database')")"
  [[ -z "$roles" ]] || fail "the copy needs roles that a new database does not have: $roles"
  [[ -n "$(query "$check_database" "SELECT to_regnamespace('app')")" ]] || fail "the copy has no schema app"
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
  trap 'exit 130' HUP INT QUIT TERM
  [[ ! -e "$copy" && ! -e "$copy.sha256" ]] || fail "$copy already exists"
  drop_check_database
  require_free_space
  : >"$copy.partial"
  partial="$copy.partial"
  in_postgres 'PGPASSWORD="$MYJCARD_BACKUP_PASSWORD" exec pg_dump -w -Fc -h /var/run/postgresql -U myjcard_backup -d myjcard' \
    </dev/null >>"$partial"
  checksum="$(checksum_line "$partial" "$copy")"
  check_database_in_use=yes
  as_superuser createdb -w -T template0 "$check_database" </dev/null
  as_superuser pg_restore -w --single-transaction --exit-on-error -d "$check_database" <"$partial"
  require_restorable_elsewhere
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

schema_id() {
  query myjcard "SELECT to_regnamespace('app')::oid"
}

end_restore_in_server() {
  in_postgres '
    for process in /proc/[0-9]*; do
      { mapfile -d "" -t arguments <"$process/cmdline"; } 2>/dev/null || continue
      for argument in "${arguments[@]}"; do
        if [[ "$argument" == "$1" && "${process##*/}" != "$$" ]]; then
          kill -KILL "${process##*/}" 2>/dev/null || true
        fi
      done
    done' _ "$restore_target" </dev/null &&
    query postgres "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity
      WHERE application_name = 'myjcard_restore'" >/dev/null &&
    [[ "$(query postgres "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'myjcard_restore'")" == 0 ]]
}

report_unfinished_restore() {
  local status=$? schema_after=""
  trap - EXIT
  trap '' HUP INT QUIT TERM
  [[ $status != 0 ]] || exit 0
  if end_restore_in_server; then
    schema_after="$(schema_id)" || schema_after=""
  fi
  if [[ -z "$schema_after" ]]; then
    printf 'error: the restore may have finished or may still be running; run %s restart, then check the data\n' \
      "docker compose -f compose.dev.yaml" >&2
  elif [[ "$schema_after" == "$schema_before" ]]; then
    printf 'error: the restore failed and changed nothing\n' >&2
  else
    printf 'error: the restore was cut off, but it had already finished: the database now holds the copy\n' >&2
  fi
  exit "$status"
}

restore() {
  verify "$1"
  require_no_sessions
  schema_before="$(schema_id)"
  [[ -n "$schema_before" ]] || fail "myjcard has no schema app, so this image did not create it"
  trap report_unfinished_restore EXIT
  trap 'exit 130' HUP INT QUIT TERM
  as_superuser pg_restore -w --clean --if-exists --single-transaction --exit-on-error -d "$restore_target" <"$1"
}

allow_connections() {
  local attempt
  for attempt in {1..30}; do
    if query postgres "ALTER DATABASE myjcard ALLOW_CONNECTIONS true"; then return 0; fi
    docker compose -f compose.dev.yaml start >&2 || ((attempt < 3)) || return 1
    sleep 1
  done
  return 1
}

report_stopped_reset() {
  local status=$?
  trap - EXIT
  trap '' HUP INT QUIT TERM
  [[ $status != 0 ]] || exit 0
  if [[ -z "$connections_blocked" ]] || allow_connections; then
    printf 'error: nothing was deleted\n' >&2
  elif [[ -z "$deletion_started" ]]; then
    printf 'error: nothing was deleted, but connections to myjcard may still be blocked; see README.md\n' >&2
  else
    printf 'error: connections to myjcard may still be blocked; the new copy has all the data; see README.md\n' >&2
  fi
  exit "$status"
}

delete_local_data() {
  local project remaining
  project="$(docker compose -f compose.dev.yaml config | sed -n 's/^name: //p')"
  [[ -n "$project" ]] || fail "nothing was deleted; Compose gave no project name"
  docker compose -f compose.dev.yaml down --volumes
  remaining="$(docker volume ls -q --filter "label=com.docker.compose.project=$project")"
  [[ -z "$remaining" ]] ||
    fail "volume $remaining was not deleted: remove the containers that docker ps -a --filter volume=$remaining lists, then run just reset $disposable"
}

reset() {
  local written output status=0
  case "$1" in
    "$disposable")
      delete_local_data
      return
      ;;
    "") ;;
    *) fail "nothing was deleted; just reset makes its own copy, or use just reset $disposable to delete without one" ;;
  esac
  trap report_stopped_reset EXIT
  trap 'exit 130' HUP INT QUIT TERM
  require_no_sessions
  written="$(written_rows)"
  (backup)
  connections_blocked=yes
  query postgres "ALTER DATABASE myjcard ALLOW_CONNECTIONS false"
  require_no_sessions
  [[ "$(written_rows)" == "$written" ]] || fail "the database changed during the backup; try again"
  output="$(mktemp)"
  deletion_started=yes
  trap '' HUP INT QUIT TERM
  printf 'deleting the local data; this can no longer be stopped\n' >&2
  set -m
  (delete_local_data) </dev/null >"$output" 2>&1 &
  wait "$!" || status=$?
  cat "$output" >&2
  rm -f "$output"
  return "$status"
}

case "${1:-}" in
  backup) backup ;;
  verify) verify "${2:?usage: scripts/local-data.sh verify COPY}" ;;
  restore) restore "${2:?usage: scripts/local-data.sh restore COPY}" ;;
  reset) reset "${2-}" ;;
  *) fail "usage: scripts/local-data.sh backup | verify COPY | restore COPY | reset [$disposable]" ;;
esac
