#!/usr/bin/env bash
set -euo pipefail

image="${1:?usage: tests/local-data.sh IMAGE}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
project="myjcard-db-recipes-$$-$(date +%s)"
work="$(mktemp -d)"
bin="$(mktemp -d)"
real_docker="$(command -v docker)"
passed=0
failed=0
export COMPOSE_PROJECT_NAME="$project" TEST_PROJECT="$project" REAL_DOCKER="$real_docker" GUARD_FILE="$bin/refused"

cleanup() {
  "$real_docker" rm -fv "$project-postgres-1" >/dev/null 2>&1 || true
  "$real_docker" volume rm "${project}_pgdata" >/dev/null 2>&1 || true
  "$real_docker" network rm "${project}_default" >/dev/null 2>&1 || true
  rm -rf "$work" "$bin"
}
trap cleanup EXIT

cat >"$bin/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
refuse() {
  echo "refused: $1" >&2
  : >"$GUARD_FILE"
  exit 99
}
[ "${*:1:3}" = "compose -f compose.dev.yaml" ] || refuse "unexpected docker command: $*"
[ -n "${TEST_PROJECT:-}" ] || refuse "no test project"
[ "${COMPOSE_PROJECT_NAME:-}" = "$TEST_PROJECT" ] || refuse "COMPOSE_PROJECT_NAME is not the test project"
grep -Fxq "name: $TEST_PROJECT" compose.dev.yaml || refuse "compose.dev.yaml does not name the test project"
name="$("$REAL_DOCKER" compose -f compose.dev.yaml config --format json | jq -r .name)" || refuse "no Compose project"
[ "$name" = "$TEST_PROJECT" ] || refuse "the Compose project is $name"
if [ -n "${FAIL_ON:-}" ] && [[ "$*" == *"$FAIL_ON"* ]]; then
  if [ "$FAIL_ON" = pg_dump ]; then "$REAL_DOCKER" "$@" | head -c 3000; fi
  [ -z "${SIGNAL_ON_FAIL:-}" ] || kill -s "$SIGNAL_ON_FAIL" "$PPID"
  echo "injected failure" >&2
  exit 1
fi
exec "$REAL_DOCKER" "$@"
SHIM

cat >"$bin/fake-docker" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *" config "* ]]; then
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
reset_with() { readme_command "just reset myjcard-YYYYMMDDTHHMMSSZ.dump" "$1"; }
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
  expect_refusal "wp007_reset_refuses_$name" "$pattern" reset_with "$damaged"
  expect_value "wp007_data_survives_$name" 42 data
}

failed_backup() {
  local name="$1"
  shift
  expect_refusal "wp007_backup_fails_$name" "saved no copy" "$@"
  expect_value "wp007_backup_leaves_no_file_$name" "$files_before" files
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

expect_ok wp007_tests_stop_without_a_project_name guard_stops COMPOSE_PROJECT_NAME=
expect_ok wp007_tests_stop_with_another_project_name guard_stops COMPOSE_PROJECT_NAME=another-project
expect_ok wp007_tests_stop_when_compose_resolves_another_project guard_stops FAKE_PROJECT=another-project
expect_ok wp007_tests_stop_without_a_test_project guard_stops TEST_PROJECT=
[ "$failed" -eq 0 ] || exit 1

expect_ok wp007_readme_backs_up_before_updating readme_backs_up_before_updating
expect_ok wp007_up_starts_the_test_project recipe up
[ "$failed" -eq 0 ] || exit 1
volume="$(volume_created)"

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
expect_ok wp007_changed_copy_precondition_accepted_before scripts/local-data.sh allow-reset altered.dump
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
expect_refusal wp007_reset_without_arguments_deletes_nothing "nothing was deleted" recipe reset
expect_refusal wp007_reset_with_an_empty_argument_deletes_nothing "nothing was deleted" recipe reset ""
expect_value wp007_data_survives_a_reset_without_arguments 42 data
expect_value wp007_refused_resets_keep_the_volume "$volume" volume_created

files_before="$(files)"
failed_backup halfway_through_the_dump env FAIL_ON=pg_dump PATH="$bin:$PATH" just backup
failed_backup when_the_trial_restore_fails env FAIL_ON=pg_restore PATH="$bin:$PATH" just backup
failed_backup when_interrupted env FAIL_ON=pg_restore SIGNAL_ON_FAIL=TERM PATH="$bin:$PATH" scripts/local-data.sh backup
expect_value wp007_failed_backups_remove_the_temporary_database myjcard,postgres,template0,template1 databases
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
expect_value wp007_unrestorable_copy_leaves_no_temporary_database myjcard,postgres,template0,template1 databases
expect_value wp007_failed_backups_keep_the_data 42 data
as_owner "DROP TABLE app.checked; DROP FUNCTION app.below(int); DROP TABLE app.limits"

as_superuser "CREATE DATABASE myjcard_backup_check"
expect_ok wp007_backup_replaces_a_leftover_temporary_database env PATH="$bin:$PATH" just backup
expect_value wp007_leftover_temporary_database_is_gone myjcard,postgres,template0,template1 databases

as_owner "UPDATE app.kept SET id = 7"
expect_ok wp007_restore_runs_as_written restore "$copy"
expect_value wp007_restore_recovers_the_data 42 data
as_owner "UPDATE app.kept SET id = 7; CREATE TABLE app.later (id int)"
expect_refusal wp007_restore_fails_with_later_objects "other objects depend on it" restore "$copy"
expect_value wp007_failed_restore_changes_nothing 7 data
expect_ok wp007_reset_with_an_intact_copy_runs_as_written reset_with "$copy"
expect_value wp007_reset_deletes_the_data 0 app_tables
expect_ok wp007_restore_after_the_reset_runs_as_written restore "$copy"
expect_value wp007_restore_after_the_reset_recovers_the_data 42 data

"$real_docker" stop "$project-postgres-1" >/dev/null
files_before="$(files)"
failed_backup when_the_database_is_stopped backup
expect_ok wp007_reset_with_a_copy_works_when_the_database_is_down reset_with "$copy"
expect_ok wp007_restore_works_after_that_reset restore "$copy"
expect_value wp007_data_recovered_after_the_database_was_down 42 data
expect_ok wp007_reset_with_explicit_confirmation recipe reset delete-local-data
expect_value wp007_confirmed_reset_deletes_the_data 0 app_tables

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
