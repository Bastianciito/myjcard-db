#!/usr/bin/env bash
set -euo pipefail

if [ -z "${DEFAULT_SIGNALS:-}" ]; then
  DEFAULT_SIGNALS=yes exec python3 -I -c 'import os, signal, sys
for name in ("SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM"):
    signal.signal(getattr(signal, name), signal.SIG_DFL)
os.execvp("bash", ["bash"] + sys.argv[1:])' "$0" "$@"
fi

image="${1:?usage: tests/local-data.sh IMAGE}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
project="myjcard-db-recipes-$$-$(date +%s)"
work="$(mktemp -d)"
bin="$(mktemp -d)"
real_docker="$(command -v docker)"
passed=0
failed=0
export COMPOSE_PROJECT_NAME="$project" TEST_PROJECT="$project" REAL_DOCKER="$real_docker" GUARD_FILE="$bin/refused"
export UNREACHABLE_FILE="$bin/unreachable"

cleanup() {
  "$real_docker" rm -f "$project-other" >/dev/null 2>&1 || true
  "$real_docker" rm -fv "$project-postgres-1" >/dev/null 2>&1 || true
  "$real_docker" volume rm "${project}_pgdata" >/dev/null 2>&1 || true
  "$real_docker" network rm "${project}_default" >/dev/null 2>&1 || true
  rm -rf "$work" "$bin"
}
trap cleanup EXIT

cat >"$bin/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
trap 'exit 130' HUP INT QUIT TERM
refuse() {
  local status=$?
  ((status <= 128)) || exit "$status"
  echo "refused: $1" >&2
  : >"$GUARD_FILE"
  exit 99
}
volumes_of_the_test_project="volume ls -q --filter label=com.docker.compose.project=${TEST_PROJECT:-}"
[ "${*:1:3}" = "compose -f compose.dev.yaml" ] || [ "$*" = "$volumes_of_the_test_project" ] || refuse "unexpected docker command: $*"
[ -n "${TEST_PROJECT:-}" ] || refuse "no test project"
[ "${COMPOSE_PROJECT_NAME:-}" = "$TEST_PROJECT" ] || refuse "COMPOSE_PROJECT_NAME is not the test project"
grep -Fxq "name: $TEST_PROJECT" compose.dev.yaml || refuse "compose.dev.yaml does not name the test project"
config="$("$REAL_DOCKER" compose -f compose.dev.yaml config --format json)" || refuse "no Compose project"
name="$(jq -r .name <<<"$config")" || refuse "no Compose project"
[ "$name" = "$TEST_PROJECT" ] || refuse "the Compose project is $name"
[ ! -e "$UNREACHABLE_FILE" ] || { echo "injected: docker is unreachable" >&2; exit 1; }
export SCRIPT_PID="$PPID"
if [ -n "${SKIP_ON:-}" ] && [[ "$*" == *"$SKIP_ON"* ]]; then exit 0; fi
if [ -n "${HOOK_ON:-}" ] && [[ "$*" == *"$HOOK_ON"* ]]; then bash -euo pipefail -c "$HOOK" </dev/null; fi
if [ -n "${FAIL_ON:-}" ] && [[ "$*" == *"$FAIL_ON"* ]]; then
  if [ "$FAIL_ON" = pg_dump ]; then "$REAL_DOCKER" "$@" | head -c 3000; fi
  [ -z "${SIGNAL_ON_FAIL:-}" ] || kill -s "$SIGNAL_ON_FAIL" "$PPID"
  echo "injected failure" >&2
  exit 1
fi
if [ -n "${LOSE_ANSWER_OF:-}" ] && [[ "$*" == *"$LOSE_ANSWER_OF"* ]]; then
  "$REAL_DOCKER" "$@"
  echo "injected: the answer was lost" >&2
  exit 1
fi
exec "$REAL_DOCKER" "$@"
SHIM

cat >"$bin/fake-docker" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *" config "* ]]; then
  [ -z "${FAKE_EXIT:-}" ] || exit "$FAKE_EXIT"
  [ -z "${FAKE_SIGNAL:-}" ] || { kill -s "$FAKE_SIGNAL" 0; sleep 1; }
  printf '{"name": "%s"}\n' "$FAKE_PROJECT"
else
  printf '%s\n' "$*" >>"$FAKE_CALLS"
fi
FAKE
chmod 0755 "$bin/docker" "$bin/fake-docker"

mkdir "$work/scripts"
cp "$repo_root/justfile" "$repo_root/.env.example" "$work/"
cp "$repo_root/scripts/local-data.sh" "$work/scripts/"
sed -e "s|^name: .*|name: $project|" -e "s|build: ./image|image: $image|" -e '/ports:/d' \
  "$repo_root/compose.dev.yaml" >"$work/compose.dev.yaml"
cd "$work"
if grep -q 'myjcard-dev' compose.dev.yaml || ! grep -Fxq "name: $project" compose.dev.yaml; then
  echo "the test copy of compose.dev.yaml does not name the test project; stopping" >&2
  exit 1
fi

pass() {
  passed=$((passed + 1))
  printf 'ok   %s\n' "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'FAIL %s\n     %s\n' "$1" "$2"
}

stop_if_refused() {
  [ ! -e "$GUARD_FILE" ] || { echo "a command did not target the test project; stopping" >&2; exit 1; }
}

expect_ok() {
  local name="$1" output
  shift
  if output="$("$@" 2>&1)"; then pass "$name"; else fail "$name" "$output"; fi
  stop_if_refused
}

expect_refusal() {
  local name="$1" pattern="$2" output
  shift 2
  if output="$("$@" 2>&1)"; then
    fail "$name" "succeeded: $output"
  elif grep -q "$pattern" <<<"$output"; then
    pass "$name"
  else
    fail "$name" "$output"
  fi
  stop_if_refused
}

expect_value() {
  local name="$1" expected="$2" output
  shift 2
  output="$("$@" 2>&1)" || true
  if [ "$output" = "$expected" ]; then pass "$name"; else fail "$name" "expected '$expected', got '$output'"; fi
  stop_if_refused
}

readme_command() {
  local command="$1" copy="${2:-}"
  grep -Fxq "$command" "$repo_root/README.md" || { printf 'not in the README: %s' "$command"; return 1; }
  PATH="$bin:$PATH" bash -euo pipefail -c "${command//myjcard-YYYYMMDDTHHMMSSZ.dump/$copy}" </dev/null
}

backup() { readme_command "just backup"; }
restore() { readme_command "just restore myjcard-YYYYMMDDTHHMMSSZ.dump" "$1"; }
reset_as_written() { readme_command "just reset"; }
start_again_from() {
  local block
  block="$(awk '/^copy=/ {inside = 1} /^```$/ {inside = 0} inside' "$repo_root/README.md")"
  [ -n "$block" ] || { printf 'not in the README'; return 1; }
  PATH="$bin:$PATH" bash -euo pipefail -c "${block//myjcard-YYYYMMDDTHHMMSSZ.dump/$1}" </dev/null
}
recipe() { PATH="$bin:$PATH" just "$@" </dev/null; }

sql() {
  local role="$1" variable="$2"
  PATH="$bin:$PATH" docker compose -f compose.dev.yaml exec -T postgres bash -c \
    'PGPASSWORD="${!2}" exec psql -X -q -w -v ON_ERROR_STOP=1 -tA -h /var/run/postgresql -U "$1" -d myjcard' \
    _ "$role" "$variable" <<<"$3"
}

as_owner() { sql myjcard_owner MYJCARD_OWNER_PASSWORD "$1"; }
as_superuser() { sql postgres POSTGRES_PASSWORD "$1"; }
databases() { as_superuser "SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database"; }
data() { as_owner "SELECT id FROM app.kept"; }
app_tables() { as_owner "SELECT count(*) FROM pg_tables WHERE schemaname = 'app'"; }
files() { find . -name 'myjcard-*' | sort; }
readme_backs_up_before_updating() {
  awk '/^## Updating an existing local database/ {inside = 1} !inside {next}
    /^just backup$/ {backup = NR} /Run `just up`, which/ {up = NR} /UPGRADE.$/ {upgrade = NR}
    END {exit !(backup && backup < up && up < upgrade)}' "$repo_root/README.md"
}
volume_created() { "$real_docker" volume inspect "${project}_pgdata" --format '{{.CreatedAt}}'; }

change_one_byte() {
  local byte
  byte="$(od -An -tu1 -j "$2" -N 1 "$1" | tr -d ' ')"
  printf "\\$(printf '%03o' "$(((byte + 1) % 60))")" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

permissions_are_private() {
  [ "$(find . -name "$copy*" -perm 600 | wc -l | tr -d ' ')" = 2 ] || { ls -l; return 1; }
}

refused_everywhere() {
  local name="$1" damaged="$2" pattern="$3"
  expect_refusal "wp007_restore_refuses_$name" "$pattern" restore "$damaged"
  expect_refusal "wp007_reset_does_not_take_$name" "just reset makes its own copy" recipe reset "$damaged"
  expect_refusal "wp007_starting_again_refuses_$name" "$pattern" start_again_from "$damaged"
  expect_value "wp007_data_survives_$name" 42 data
}

failed_backup() {
  local name="$1"
  shift
  expect_refusal "wp007_backup_fails_$name" "saved no copy" "$@"
  expect_value "wp007_backup_leaves_no_file_$name" "$files_before" files
}

failed_reset() {
  local name="$1" pattern="$2" output
  shift 2
  if output="$("$@" 2>&1)"; then
    fail "wp007_reset_fails_$name" "succeeded: $output"
  elif grep -q "$pattern" <<<"$output" && grep -q "nothing was deleted" <<<"$output"; then
    pass "wp007_reset_fails_$name"
  else
    fail "wp007_reset_fails_$name" "$output"
  fi
  stop_if_refused
  expect_value "wp007_reset_keeps_the_volume_$name" "$volume" volume_created
}

while_connected() {
  local status=0 holder
  sql myjcard_app MYJCARD_APP_PASSWORD "SELECT pg_sleep(60)" >/dev/null 2>&1 &
  holder=$!
  wait_until 1 sessions_of_app
  "$@" || status=$?
  as_superuser "SELECT count(pg_terminate_backend(pid, 5000)) FROM pg_stat_activity WHERE usename = 'myjcard_app'" >/dev/null
  wait "$holder" || true
  return "$status"
}

sessions_of_app() { as_superuser "SELECT count(*) FROM pg_stat_activity WHERE usename = 'myjcard_app'"; }
restore_sessions() { as_superuser "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'myjcard_restore'"; }
waiting_restores() {
  as_superuser "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'myjcard_restore' AND wait_event_type = 'Lock'"
}
readers() { as_superuser "SELECT count(*) FROM pg_stat_activity WHERE usename = 'myjcard_owner' AND query LIKE '%pg_sleep%'"; }

restore_started() { [ ! -e "$bin/restoring" ] || echo yes; }

wait_until() {
  local expected="$1" attempt
  shift
  for attempt in $(seq 1 300); do
    [ "$("$@")" != "$expected" ] || return 0
    sleep 0.05
  done
  printf 'still not %s after %s attempts: %s\n' "$expected" "$attempt" "$*" >&2
  return 1
}

start_restore_in_its_own_group() {
  set -m
  PATH="$bin:$PATH" just restore "$copy" >"$bin/restore-output" 2>&1 </dev/null &
  restore_group=$!
  set +m
}

interrupt_restore() {
  kill -s "${1:-INT}" -- "-$restore_group" 2>/dev/null || true
  wait "$restore_group" || true
}

reader='"$REAL_DOCKER" compose -f compose.dev.yaml exec -T postgres bash -c "PGPASSWORD=\$MYJCARD_OWNER_PASSWORD \
  psql -X -q -h /var/run/postgresql -U myjcard_owner -d myjcard \
  -c \"BEGIN; TABLE app.kept; SELECT pg_sleep(12); COMMIT\"" >/dev/null 2>&1 & sleep 1.5'

interrupted_while_waiting_for_a_lock() {
  HOOK_ON=pg_restore HOOK="$reader" start_restore_in_its_own_group
  wait_until 1 waiting_restores || return 1
  interrupt_restore
  grep -q 'the restore failed and changed nothing' "$bin/restore-output" || { cat "$bin/restore-output"; return 1; }
  [ "$(restore_sessions)" = 0 ] || { printf 'the restore is still in the server'; return 1; }
  [ "$(readers)" = 1 ] || { printf 'the lock was released too early to prove anything'; return 1; }
  wait_until 0 readers || return 1
  sleep 1
  [ "$(data)" = 7 ] || { printf 'the data changed: %s' "$(data)"; return 1; }
}

processes_in_the_container() { "$real_docker" top "$project-postgres-1" -eo pid,args; }
unconnected_restores() { processes_in_the_container | grep -c '[p]g_restore .*application_name=myjcard_restore' || true; }
in_container_as_root() { "$real_docker" exec -i -u 0:0 "$project-postgres-1" bash -c "$1"; }

interrupted_before_it_connects() {
  local found status=0
  in_container_as_root 'cat >/usr/local/sbin/pg_restore; chmod 0755 /usr/local/sbin/pg_restore' <<'SLOW'
#!/bin/bash
for _ in {1..200}; do sleep 0.1; done
SLOW
  start_restore_in_its_own_group
  wait_until 1 unconnected_restores || status=1
  interrupt_restore
  found="$(unconnected_restores)"
  in_container_as_root 'rm /usr/local/sbin/pg_restore'
  [ "$status" = 0 ] || return 1
  [ "$found" = 0 ] || { printf 'pg_restore still runs in the container'; return 1; }
  grep -q 'the restore failed and changed nothing' "$bin/restore-output" || { cat "$bin/restore-output"; return 1; }
}

interrupted_but_its_session_remains() {
  SKIP_ON="pg_terminate_backend" HOOK_ON=pg_restore HOOK="$reader" start_restore_in_its_own_group
  wait_until 1 waiting_restores || return 1
  interrupt_restore
  [ "$(restore_sessions)" = 1 ] || { printf 'the session ended too early to prove anything'; return 1; }
  grep -q 'may still be running' "$bin/restore-output" || { cat "$bin/restore-output"; return 1; }
}

quit_reports_what_happened() {
  HOOK_ON=pg_restore HOOK="$reader" start_restore_in_its_own_group
  wait_until 1 waiting_restores || return 1
  interrupt_restore QUIT
  wait_until yes restore_reported || { cat "$bin/restore-output"; return 1; }
  [ "$(restore_sessions)" = 0 ] || { printf 'the restore is still in the server'; return 1; }
  wait_until 0 readers || return 1
  [ "$(data)" = 7 ] || { printf 'the data changed: %s' "$(data)"; return 1; }
}
restore_reported() { ! grep -q 'the restore failed and changed nothing' "$bin/restore-output" || echo yes; }

allow_connections_as_written() {
  local command
  command="$(grep -F 'ALLOW_CONNECTIONS true' "$repo_root/README.md")" || { printf 'not in the README'; return 1; }
  PATH="$bin:$PATH" bash -euo pipefail -c "$command" </dev/null
}
deletion_started() { [ ! -e "$bin/deleting" ] || echo yes; }
deletion_finishes_when_interrupted() {
  local signal="$1" delay="$2" reset_group tables
  rm -f "$bin/deleting"
  as_owner "CREATE TABLE IF NOT EXISTS app.kept (id int)"
  set -m
  HOOK_ON="down --volumes" HOOK=": >'$bin/deleting'" PATH="$bin:$PATH" just reset >"$bin/reset-output" 2>&1 </dev/null &
  reset_group=$!
  set +m
  wait_until yes deletion_started || return 1
  sleep "$delay"
  kill -s "$signal" -- "-$reset_group" 2>/dev/null || true
  wait "$reset_group" || true
  grep -q 'can no longer be stopped' "$bin/reset-output" || { cat "$bin/reset-output"; return 1; }
  if grep -E 'nothing was deleted|may still be blocked' "$bin/reset-output"; then return 1; fi
  wait_until yes deletion_ended || { printf 'the script still runs'; return 1; }
  recipe up || return 1
  tables="$(app_tables 2>&1)"
  [ "$tables" = 0 ] || { printf 'tables: %s, output: %s' "$tables" "$(<"$bin/reset-output")"; return 1; }
}
deletion_ended() { pgrep -g "$reset_group" >/dev/null || echo yes; }
container() { "$real_docker" inspect "$project-postgres-1" --format '{{.Id}}'; }
reset_in_a_terminal_that_stops_background_output() {
  PATH="$bin:$PATH" python3 -I - <<'TERMINAL'
import os, pty, select, signal, sys, termios, time
pid, terminal = pty.fork()
if pid == 0:
    settings = termios.tcgetattr(0)
    settings[3] |= termios.TOSTOP
    termios.tcsetattr(0, termios.TCSANOW, settings)
    os.execvp("just", ["just", "reset"])
deadline = time.time() + 90
while time.time() < deadline:
    if select.select([terminal], [], [], 1)[0]:
        try:
            data = os.read(terminal, 65536)
        except OSError:
            data = b""
        if not data:
            sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
        sys.stdout.buffer.write(data)
print("the reset froze")
os.kill(pid, signal.SIGKILL)
sys.exit(1)
TERMINAL
}
superuser_elsewhere() {
  PATH="$bin:$PATH" docker compose -f compose.dev.yaml exec -T postgres bash -c \
    'PGPASSWORD="$POSTGRES_PASSWORD" exec psql -X -q -w -tA -h /var/run/postgresql -U postgres -d postgres -c "$1"' _ "$1" </dev/null
}
without_automatic_maintenance() {
  as_superuser "ALTER SYSTEM SET autovacuum = off"
  as_superuser "SELECT pg_reload_conf()" >/dev/null
}
stopped_reset() {
  failed_reset "$@"
  expect_value "wp007_connections_are_allowed_again_$1" 7 data
}

message_matches_what_happened() {
  local delay="$1" marks output
  as_owner "UPDATE app.big SET mark = 'new'"
  rm -f "$bin/restoring"
  HOOK_ON=pg_restore HOOK=": >'$bin/restoring'" start_restore_in_its_own_group
  wait_until yes restore_started || return 1
  sleep "$delay"
  interrupt_restore
  [ "$(restore_sessions)" = 0 ] || { printf 'the restore is still in the server'; return 1; }
  sleep 1
  marks="$(as_owner "SELECT string_agg(DISTINCT mark, ',') FROM app.big")"
  output="$(<"$bin/restore-output")"
  case "$marks:$output" in
    new:*"changed nothing"*) echo unchanged >>"$bin/outcomes" ;;
    old:*"had already finished"*) echo finished-before-the-interruption >>"$bin/outcomes" ;;
    old:) echo completed >>"$bin/outcomes" ;;
    *) printf '%s after %s s: %s' "$marks" "$delay" "$output"; return 1 ;;
  esac
}

guard_stops() {
  local output
  : >"$bin/calls"
  if output="$(env REAL_DOCKER="$bin/fake-docker" FAKE_PROJECT="$project" FAKE_CALLS="$bin/calls" "$@" \
    "$bin/docker" compose -f compose.dev.yaml ps 2>&1)"; then
    printf 'not refused: %s' "$output"
    return 1
  fi
  [ -e "$GUARD_FILE" ] || { printf '%s' "$output"; return 1; }
  rm "$GUARD_FILE"
  [ ! -s "$bin/calls" ] || { printf 'reached docker: %s' "$(<"$bin/calls")"; return 1; }
}

interrupted_guard_reaches_nothing() {
  local guard
  : >"$bin/calls"
  set -m
  env REAL_DOCKER="$bin/fake-docker" FAKE_PROJECT="$project" FAKE_CALLS="$bin/calls" "$@" \
    "$bin/docker" compose -f compose.dev.yaml ps >/dev/null 2>&1 &
  guard=$!
  set +m
  if wait "$guard"; then
    printf 'not stopped'
    return 1
  fi
  [ ! -s "$bin/calls" ] || { printf 'reached docker: %s' "$(<"$bin/calls")"; return 1; }
  [ ! -e "$GUARD_FILE" ] || { rm "$GUARD_FILE"; printf 'reported as a wrong project'; return 1; }
}

for signal in HUP INT QUIT TERM; do
  expect_ok "wp007_tests_do_not_take_${signal}_for_a_wrong_project" interrupted_guard_reaches_nothing FAKE_SIGNAL="$signal"
done
expect_ok wp007_tests_do_not_take_an_interrupted_docker_for_a_wrong_project interrupted_guard_reaches_nothing FAKE_EXIT=130
expect_ok wp007_tests_stop_without_a_project_name guard_stops COMPOSE_PROJECT_NAME=
expect_ok wp007_tests_stop_with_another_project_name guard_stops COMPOSE_PROJECT_NAME=another-project
expect_ok wp007_tests_stop_when_compose_resolves_another_project guard_stops FAKE_PROJECT=another-project
expect_ok wp007_tests_stop_without_a_test_project guard_stops TEST_PROJECT=
[ "$failed" -eq 0 ] || exit 1

expect_ok wp007_readme_backs_up_before_updating readme_backs_up_before_updating
expect_ok wp007_up_starts_the_test_project recipe up
[ "$failed" -eq 0 ] || exit 1
volume="$(volume_created)"
without_automatic_maintenance

as_owner "CREATE TABLE app.kept (id int); INSERT INTO app.kept VALUES (42)"
if copy="$(backup 2>"$bin/backup-errors")"; then
  pass wp007_backup_runs_as_written
else
  fail wp007_backup_runs_as_written "$(<"$bin/backup-errors")"
  exit 1
fi
expect_value wp007_backup_prints_only_the_name_of_the_copy "./$copy" find . -name 'myjcard-*.dump'
expect_ok wp007_backup_and_checksum_are_private permissions_are_private
expect_value wp007_backup_removes_the_temporary_database myjcard,postgres,template0,template1 databases
expect_value wp007_backup_keeps_the_data 42 data

cp "$copy" altered.dump
sed "s/$copy/altered.dump/" "$copy.sha256" >altered.dump.sha256
expect_ok wp007_changed_copy_precondition_accepted_before restore altered.dump
change_one_byte altered.dump 13
refused_everywhere a_changed_byte altered.dump "is not the copy that just backup checked"
size="$(wc -c <"$copy")"
head -c "$((size / 2))" "$copy" >cut.dump
sed "s/$copy/cut.dump/" "$copy.sha256" >cut.dump.sha256
refused_everywhere a_cut_copy cut.dump "is not the copy that just backup checked"
cp "$copy" unchecked.dump
refused_everywhere a_copy_without_checksum unchecked.dump "has no saved checksum"
: >unchecked.dump.sha256
refused_everywhere an_empty_checksum unchecked.dump "is not the copy that just backup checked"
cp "$copy.sha256" unchecked.dump.sha256
refused_everywhere the_checksum_of_another_copy unchecked.dump "is not the copy that just backup checked"
refused_everywhere a_missing_copy absent.dump "there is no copy named"
expect_refusal wp007_reset_does_not_take_an_intact_copy "just reset makes its own copy" recipe reset "$copy"
expect_value wp007_data_survives_a_reset_with_a_copy 42 data
expect_value wp007_refused_resets_keep_the_volume "$volume" volume_created

files_before="$(files)"
failed_backup halfway_through_the_dump env FAIL_ON=pg_dump PATH="$bin:$PATH" just backup
failed_backup when_the_trial_restore_fails env FAIL_ON=pg_restore PATH="$bin:$PATH" just backup
failed_backup when_interrupted env FAIL_ON=pg_restore SIGNAL_ON_FAIL=TERM PATH="$bin:$PATH" scripts/local-data.sh backup
expect_value wp007_failed_backups_remove_the_temporary_database myjcard,postgres,template0,template1 databases
failed_backup when_quit env FAIL_ON=pg_restore SIGNAL_ON_FAIL=QUIT PATH="$bin:$PATH" scripts/local-data.sh backup
expect_value wp007_quit_backup_removes_the_temporary_database myjcard,postgres,template0,template1 databases
failed_backup when_the_temporary_database_cannot_be_removed env FAIL_ON=dropdb PATH="$bin:$PATH" just backup

mkdir "$bin/fixed"
printf '#!/usr/bin/env bash\necho %s\n' "$(sed 's/^myjcard-//; s/\.dump$//' <<<"$copy")" >"$bin/fixed/date"
chmod 0755 "$bin/fixed/date"
content="$(cksum "$copy" "$copy.sha256")"
failed_backup when_the_name_is_taken env PATH="$bin/fixed:$bin:$PATH" just backup
expect_value wp007_backup_never_overwrites_a_copy "$content" cksum "$copy" "$copy.sha256"

as_owner "SET search_path = app; CREATE TABLE limits (top int); INSERT INTO limits VALUES (9);
  CREATE FUNCTION below(int) RETURNS boolean LANGUAGE sql AS 'SELECT \$1 < max(top) FROM limits';
  CREATE TABLE checked (id int CHECK (app.below(id))); INSERT INTO checked VALUES (1)"
failed_backup when_the_copy_cannot_be_restored backup
failed_reset when_the_copy_cannot_be_restored "saved no copy" reset_as_written
expect_value wp007_unrestorable_copy_leaves_no_temporary_database myjcard,postgres,template0,template1 databases
expect_value wp007_failed_backups_keep_the_data 42 data
as_owner "DROP TABLE app.checked; DROP FUNCTION app.below(int); DROP TABLE app.limits"

as_superuser "CREATE ROLE helper; GRANT USAGE ON SCHEMA app TO helper; CREATE ROLE unused"
expect_refusal wp007_backup_names_the_roles_a_new_database_lacks "does not have: helper$" backup
expect_value wp007_backup_leaves_no_file_when_a_role_is_missing "$files_before" files
failed_reset when_a_role_is_missing "does not have: helper$" reset_as_written
as_superuser "REVOKE USAGE ON SCHEMA app FROM helper; DROP ROLE helper, unused"

as_superuser "ALTER SCHEMA app RENAME TO elsewhere"
expect_refusal wp007_backup_refuses_a_database_without_the_schema "the copy has no schema app" backup
expect_value wp007_backup_leaves_no_file_without_the_schema "$files_before" files
failed_reset without_the_schema "the copy has no schema app" reset_as_written
expect_refusal wp007_restore_refuses_a_database_without_the_schema "myjcard has no schema app" restore "$copy"
as_superuser "ALTER SCHEMA elsewhere RENAME TO app"

as_superuser "CREATE DATABASE myjcard_backup_check"
"$real_docker" exec -u 0:0 "$project-postgres-1" bash -c \
  'printf "#!/bin/sh\\necho Avail\\necho 200000000\\n" >/usr/local/sbin/df; chmod 0755 /usr/local/sbin/df'
expect_refusal wp007_backup_stops_without_room_for_the_trial "needs [0-9]* MB free in the database volume, which has 190 MB" \
  env FAIL_ON=pg_dump PATH="$bin:$PATH" just backup
expect_value wp007_backup_removes_a_leftover_database_before_the_space_check myjcard,postgres,template0,template1 databases
expect_value wp007_backup_leaves_no_file_without_room "$files_before" files
failed_reset without_room_for_the_trial "MB free in the database volume" reset_as_written
"$real_docker" exec -u 0:0 "$project-postgres-1" rm /usr/local/sbin/df

expect_refusal wp007_backup_notices_a_copy_that_changes_during_the_trial "changed during the backup" \
  env HOOK_ON=pg_restore HOOK='printf x >>"$(ls ./*.partial)"' PATH="$bin:$PATH" just backup
expect_value wp007_backup_leaves_no_file_when_the_copy_changes "$files_before" files

as_superuser "CREATE DATABASE myjcard_backup_check"
expect_ok wp007_backup_replaces_a_leftover_temporary_database env PATH="$bin:$PATH" just backup
expect_value wp007_leftover_temporary_database_is_gone myjcard,postgres,template0,template1 databases

as_owner "UPDATE app.kept SET id = 7"
expect_refusal wp007_restore_refuses_while_another_session_is_connected "stop the API.*myjcard_app" while_connected restore "$copy"
expect_value wp007_refused_restore_changes_nothing 7 data
failed_reset while_another_session_is_connected "stop the API.*myjcard_app" while_connected reset_as_written
expect_ok wp007_interrupted_restore_waiting_for_a_lock_changes_nothing interrupted_while_waiting_for_a_lock
expect_refusal wp007_restore_admits_when_the_outcome_is_unknown "may have finished or may still be running; run docker compose -f compose.dev.yaml restart, then check the data" \
  env HOOK_ON=pg_restore HOOK=': >"$UNREACHABLE_FILE"' FAIL_ON=pg_restore PATH="$bin:$PATH" just restore "$copy"
rm "$UNREACHABLE_FILE"
expect_ok wp007_quit_restore_ends_in_the_server_and_says_so quit_reports_what_happened
expect_ok wp007_restore_interrupted_before_it_connects_is_ended interrupted_before_it_connects
expect_ok wp007_restore_does_not_claim_an_outcome_while_its_session_remains interrupted_but_its_session_remains
wait_until 0 readers
wait_until 0 restore_sessions
expect_value wp007_that_restore_changed_nothing 7 data
expect_refusal wp007_restore_reports_even_when_interrupted_again "had already finished" \
  env LOSE_ANSWER_OF=pg_restore HOOK_ON=pg_terminate_backend HOOK='kill -TERM "$SCRIPT_PID"' PATH="$bin:$PATH" just restore "$copy"
as_owner "UPDATE app.kept SET id = 7"
expect_refusal wp007_restore_says_when_it_had_already_finished "had already finished: the database now holds the copy" \
  env LOSE_ANSWER_OF=pg_restore PATH="$bin:$PATH" just restore "$copy"
expect_value wp007_that_restore_had_really_finished 42 data
as_owner "UPDATE app.kept SET id = 7"
expect_ok wp007_restore_runs_as_written restore "$copy"
expect_value wp007_restore_recovers_the_data 42 data
as_owner "UPDATE app.kept SET id = 7; CREATE TABLE app.later (id int)"
expect_refusal wp007_restore_fails_with_later_objects "other objects depend on it" restore "$copy"
expect_refusal wp007_failed_restore_says_that_nothing_changed "failed and changed nothing" restore "$copy"
expect_value wp007_failed_restore_changes_nothing 7 data

writer='"$REAL_DOCKER" compose -f compose.dev.yaml exec -T postgres bash -c "PGPASSWORD=\$MYJCARD_OWNER_PASSWORD \
  psql -X -q -h /var/run/postgresql -U myjcard_owner -d myjcard -c \"INSERT INTO app.later VALUES (1)\""'
failed_reset when_data_is_written_during_the_backup "changed during the backup" \
  env HOOK_ON=pg_dump HOOK="$writer" PATH="$bin:$PATH" just reset
stopped_reset when_data_is_written_after_the_backup "changed during the backup" \
  env HOOK_ON="ALLOW_CONNECTIONS false" HOOK="$writer" PATH="$bin:$PATH" just reset
stopped_reset when_a_client_connects_after_the_backup "stop the API.*myjcard_owner" \
  env HOOK_ON="ALLOW_CONNECTIONS false" HOOK="$reader" PATH="$bin:$PATH" just reset
wait_until 0 readers
stopped_reset when_the_deletion_fails "injected failure" env FAIL_ON="down --volumes" PATH="$bin:$PATH" just reset
for signal in HUP INT QUIT TERM; do
  stopped_reset "when_interrupted_by_$signal" "nothing was deleted" \
    env HOOK_ON="ALLOW_CONNECTIONS false" HOOK="kill -$signal \"\$SCRIPT_PID\"" PATH="$bin:$PATH" just reset
done
stopped_reset when_interrupted_again_while_stopping "injected failure" \
  env FAIL_ON="ALLOW_CONNECTIONS false" HOOK_ON="ALLOW_CONNECTIONS true" HOOK='kill -TERM "$SCRIPT_PID"' PATH="$bin:$PATH" just reset
original_container="$(container)"
stopped_reset when_the_container_was_already_stopped "injected failure" \
  env FAIL_ON="down --volumes" HOOK_ON="down --volumes" HOOK='"$REAL_DOCKER" stop "$TEST_PROJECT-postgres-1"' \
  PATH="$bin:$PATH" just reset
expect_value wp007_the_stopped_container_is_started_and_not_replaced "$original_container" container
expect_refusal wp007_reset_says_when_connections_may_stay_blocked "may still be blocked.*README" \
  env HOOK_ON="down --volumes" HOOK=': >"$UNREACHABLE_FILE"; exit 1' PATH="$bin:$PATH" just reset
rm "$UNREACHABLE_FILE"
expect_value wp007_the_block_stayed_behind f superuser_elsewhere "SELECT datallowconn FROM pg_database WHERE datname = 'myjcard'"
expect_ok wp007_readme_allows_connections_again allow_connections_as_written
expect_value wp007_connections_work_after_the_readme_command 7 data

"$real_docker" create --name "$project-other" -v "${project}_pgdata:/held" "$image" true >/dev/null
expect_refusal wp007_reset_fails_when_the_volume_was_not_deleted "volume ${project}_pgdata was not deleted.*just reset delete-local-data" \
  reset_as_written
expect_value wp007_the_volume_was_really_not_deleted "$volume" volume_created
expect_ok wp007_up_after_a_volume_that_was_not_deleted recipe up
expect_ok wp007_readme_allows_connections_after_a_volume_that_was_not_deleted allow_connections_as_written
expect_value wp007_data_survives_a_volume_that_was_not_deleted 7 data
expect_refusal wp007_confirmed_reset_fails_when_the_volume_was_not_deleted \
  "volume ${project}_pgdata was not deleted.*just reset delete-local-data" recipe reset delete-local-data
"$real_docker" rm "$project-other" >/dev/null
expect_ok wp007_up_after_a_confirmed_reset_that_failed recipe up
expect_value wp007_data_survives_a_confirmed_reset_that_failed 7 data
failed_reset halfway_through_its_backup "saved no copy" env FAIL_ON=pg_dump PATH="$bin:$PATH" just reset
if fresh="$(reset_as_written 2>"$bin/reset-errors" | grep '^myjcard-.*\.dump$')"; then
  pass wp007_reset_prints_the_name_of_its_fresh_copy
else
  fail wp007_reset_prints_the_name_of_its_fresh_copy "$(<"$bin/reset-errors")"
  exit 1
fi
expect_value wp007_reset_deletes_the_data 0 app_tables
expect_ok wp007_fresh_copy_restores_as_written restore "$fresh"
expect_value wp007_fresh_copy_holds_the_latest_data 7,2 as_owner \
  "SELECT (SELECT id FROM app.kept) || ',' || (SELECT count(*) FROM app.later)"
expect_ok wp007_reset_before_an_older_copy env HOOK_ON="down --volumes" \
  HOOK="if $writer 2>'$bin/late-write'; then echo written >>'$bin/late-write'; fi" PATH="$bin:$PATH" just reset
expect_ok wp007_no_client_can_write_just_before_the_deletion grep -q "not currently accepting connections" "$bin/late-write"
expect_ok wp007_restore_of_the_older_copy restore "$copy"
expect_value wp007_older_copy_recovers_its_data 42 data

as_owner "CREATE TABLE app.big AS SELECT g AS id, 'old' AS mark, repeat('x', 100) AS pad FROM generate_series(1, 300000) AS g"
small_copy="$copy"
sleep 1
copy="$(backup 2>/dev/null)"
for delay in 0 0.02 0.04 0.06 0.08 0.1 0.15 0.2 0.3 0.6; do
  expect_ok "wp007_message_is_true_when_interrupted_after_${delay//./_}_s_of_restoring" message_matches_what_happened "$delay"
done
printf '     outcomes: %s\n' "$(sort "$bin/outcomes" | uniq -c | tr -s ' \n' ' ')"
copy="$small_copy"

without_automatic_maintenance
for signal in HUP INT QUIT TERM; do
  for delay in 0 0.1 0.2 0.3; do
    expect_ok "wp007_deletion_finishes_after_${signal}_at_${delay//./_}_s" deletion_finishes_when_interrupted "$signal" "$delay"
  done
done
as_owner "CREATE TABLE IF NOT EXISTS app.kept (id int)"
expect_ok wp007_reset_does_not_freeze_with_tostop reset_in_a_terminal_that_stops_background_output
expect_value wp007_reset_with_tostop_deletes_the_data 0 app_tables
expect_ok wp007_copy_restores_after_an_interrupted_deletion restore "$copy"

volume="$(volume_created)"
"$real_docker" stop "$project-postgres-1" >/dev/null
files_before="$(files)"
failed_backup when_the_database_is_stopped backup
failed_reset when_the_database_is_stopped "nothing was deleted" reset_as_written
expect_ok wp007_starting_again_works_when_the_database_is_down start_again_from "$copy"
expect_value wp007_data_recovered_after_the_database_was_down 42 data
expect_ok wp007_reset_with_explicit_confirmation recipe reset delete-local-data
expect_value wp007_confirmed_reset_deletes_the_data 0 app_tables

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
