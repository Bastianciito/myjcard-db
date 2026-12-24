#!/usr/bin/env bash
set -euo pipefail

image="${1:?usage: tests/privileges.sh IMAGE}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
run_id="myjcard-db-test-$$-$(date +%s)"
network="$run_id"
server="$run_id-env"
server_files="$run_id-files"
server_missing="$run_id-missing"
server_open="$run_id-open"
server_root="$run_id-root"
server_both="$run_id-both"
server_admin="$run_id-admin"
server_cidr_all="$run_id-cidr-all"
server_cidr_inject="$run_id-cidr-inject"
server_cidr_bad_ip="$run_id-cidr-bad-ip"
server_samehost="$run_id-samehost"
server_ipv6="$run_id-ipv6"
server_cidr_leading_zero="$run_id-cidr-leading-zero"
server_ipv6_colon="$run_id-ipv6-colon"
server_ipv6_nine_groups="$run_id-ipv6-nine-groups"
server_hold="$run_id-hold"
half_seed="$run_id-half-seed"
server_half="$run_id-half"
half_volume="$run_id-half"
client="$run_id-client"
metrics_network="$run_id-metrics"
server_metrics="$run_id-metrics"
client_metrics="$run_id-metrics-client"
server_missing_metrics="$run_id-missing-metrics"
metrics_cidr_cases=(
  "keyword-samenet=samenet"
  "keyword-samehost=samehost"
  "keyword-all=all"
  "open-ipv4=0.0.0.0/0"
  "open-ipv6=::/0"
  "extra-tokens=10.0.0.0/8 trust"
  "extra-line=10.0.0.0/8"$'\n'"host all all all trust"
  "address-without-prefix=10.0.0.1"
  "invalid-ip=999.0.0.0/8"
  "leading-zero-octet=010.0.0.0/8"
  "ipv6-single-colon=:/1"
  "ipv6-nine-groups=1:2:3:4:5:6:7:8:9/64"
)
origin_conflict_cases=(
  "default-samenet=;192.0.2.0/24"
  "explicit-samenet=samenet;192.0.2.0/24"
  "samehost=samehost;192.0.2.0/24"
  "same-ipv4=10.77.0.0/16;10.77.0.0/16"
  "same-ipv6=fd00:db8::/64;fd00:db8:0:0::/64"
)
large_object_writes=(
  "lo_creat(-1)"
  "lo_create(0)"
  "lo_from_bytea(0, 'x')"
  "lo_put(1, 0, 'x')"
  "lowrite(0, 'x')"
  "lo_truncate(0, 0)"
  "lo_truncate64(0, 0)"
  "lo_import('/etc/hostname')"
  "lo_import('/etc/hostname', 1)"
)
server_upgrade="$run_id-upgrade"
secrets_dir="$(mktemp -d)"
compose_dir="$(mktemp -d)"
hold_dir="$(mktemp -d)"
readme_dir="$(mktemp -d)"
data_dir=/var/lib/postgresql/18/docker
marker="$data_dir/myjcard-initdb-complete"
healthcheck_args=(pg_isready -h 127.0.0.1 -U myjcard_app -d myjcard)
healthcheck="${healthcheck_args[*]}"
socket=/var/run/postgresql
passed=0
failed=0

cleanup() {
  local metrics_case
  for metrics_case in "${metrics_cidr_cases[@]}"; do
    docker rm -fv "$run_id-metrics-${metrics_case%%=*}" >/dev/null 2>&1 || true
  done
  for metrics_case in "${origin_conflict_cases[@]}"; do
    docker rm -fv "$run_id-origins-${metrics_case%%=*}" >/dev/null 2>&1 || true
  done
  docker rm -fv "$server" "$server_files" "$server_missing" "$server_open" "$server_root" "$server_both" \
    "$server_admin" "$server_cidr_all" "$server_cidr_inject" "$server_cidr_bad_ip" \
    "$server_samehost" "$server_ipv6" "$server_cidr_leading_zero" "$server_ipv6_colon" \
    "$server_ipv6_nine_groups" "$server_hold" "$half_seed" "$server_half" \
    "$client" "$server_metrics" "$client_metrics" "$server_missing_metrics" "$server_upgrade" >/dev/null 2>&1 || true
  docker volume rm "$half_volume" >/dev/null 2>&1 || true
  docker network rm "$network" "$metrics_network" >/dev/null 2>&1 || true
  rm -rf "$secrets_dir" "$compose_dir" "$hold_dir" "$readme_dir"
}
trap cleanup EXIT

random_secret() {
  od -An -N18 -tx1 /dev/urandom | tr -d ' \n'
}

pw_postgres="$(random_secret)"
pw_myjcard_owner="$(random_secret)"
pw_myjcard_app="$(random_secret)'\"\$;\\ x"
pw_myjcard_ro="$(random_secret)"
pw_myjcard_backup="$(random_secret)"
pw_myjcard_metrics="$(random_secret)"
roles="postgres myjcard_owner myjcard_app myjcard_ro myjcard_backup myjcard_metrics"

password_of() {
  local var="pw_$1"
  printf '%s' "${!var}"
}

pass() {
  passed=$((passed + 1))
  printf 'ok   %s\n' "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'FAIL %s\n     %s\n' "$1" "$2"
}

run_sql() {
  local container="$1" host="$2" role="$3" password="$4" sql="$5" database="${6:-myjcard}"
  PGPASSWORD="$password" docker exec -i -e PGPASSWORD "$container" \
    psql -X -q -w -v ON_ERROR_STOP=1 -tA -h "$host" -U "$role" -d "$database" <<<"$sql" 2>&1
}

as_role() {
  run_sql "$client" "$server" "$1" "$(password_of "$1")" "$2"
}

as_superuser() {
  run_sql "$server" "$socket" postgres "$pw_postgres" "$1"
}

from_backend() {
  run_sql "$client" "$server_metrics" "$1" "$(password_of "$1")" "$2"
}

from_metrics_subnet() {
  run_sql "$client_metrics" "$server_metrics" "$1" "$(password_of "$1")" "$2" "${3:-myjcard}"
}

superuser_of_metrics_server() {
  run_sql "$server_metrics" "$socket" postgres "$pw_postgres" "$1"
}

expect_ok() {
  local name="$1" output
  shift
  if output="$("$@")"; then pass "$name"; else fail "$name" "$output"; fi
}

expect_value() {
  local name="$1" expected="$2" output
  shift 2
  if output="$("$@")" && [ "$output" = "$expected" ]; then
    pass "$name"
  else
    fail "$name" "expected '$expected', got '$output'"
  fi
}

expect_error() {
  local name="$1" pattern="$2" output
  shift 2
  if output="$("$@")"; then
    fail "$name" "succeeded: $output"
  elif grep -Eq "$pattern" <<<"$output"; then
    pass "$name"
  else
    fail "$name" "$output"
  fi
}

wait_ready() {
  local container="$1" attempt
  for attempt in $(seq 1 120); do
    if docker exec "$client" pg_isready -q -h "$container" -d myjcard; then
      return 0
    fi
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != true ]; then
      break
    fi
    sleep 0.5
  done
  printf 'server %s did not become ready (attempt %s)\n' "$container" "$attempt" >&2
  docker logs "$container" >&2 || true
  return 1
}

exit_code_after_stop() {
  local container="$1" attempt
  for attempt in $(seq 1 120); do
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != true ]; then
      docker inspect -f '{{.State.ExitCode}}' "$container"
      return 0
    fi
    sleep 0.5
  done
  printf 'still running after %s attempts\n' "$attempt"
  return 1
}

init_aborts() {
  local container="$1" pattern="$2" code
  code="$(exit_code_after_stop "$container")" || { printf '%s' "$code"; return 1; }
  if [ "$code" = 0 ]; then
    printf 'exit code 0'
    return 1
  fi
  if ! grep -Eq "$pattern" <<<"$(docker logs "$container" 2>&1)"; then
    printf 'logs lack %s' "$pattern"
    return 1
  fi
}

aborts_before_initdb() {
  init_aborts "$1" "$2" || return 1
  if docker cp "$1:$data_dir/PG_VERSION" - >/dev/null 2>&1; then
    printf 'initdb ran before the input was rejected'
    return 1
  fi
}

stays_down_after_restart() {
  local container="$1" pattern="$2" code count
  docker start "$container" >/dev/null 2>&1 || true
  code="$(exit_code_after_stop "$container")" || { printf '%s' "$code"; return 1; }
  if [ "$code" = 0 ]; then
    printf 'restart exited 0'
    return 1
  fi
  count="$(grep -Ec "$pattern" <<<"$(docker logs "$container" 2>&1)" || true)"
  if [ "$count" -lt 2 ]; then
    printf 'restart did not fail with %s' "$pattern"
    return 1
  fi
  if grep -q 'database system is ready to accept connections' <<<"$(docker logs "$container" 2>&1)"; then
    printf 'server accepted connections'
    return 1
  fi
  if docker exec "$client" pg_isready -q -h "$container" -d myjcard >/dev/null 2>&1; then
    printf 'server is serving'
    return 1
  fi
}

half_volume_has_permissive_cluster() {
  docker run --rm -v "$half_volume:/var/lib/postgresql" --entrypoint bash "$image" -c '
    test -s "$1/PG_VERSION" || { echo "no PG_VERSION"; exit 1; }
    test ! -e "$2" || { echo "marker present"; exit 1; }
    grep -q "^host all all all scram-sha-256" "$1/pg_hba.conf" || { echo "no permissive rule"; exit 1; }' \
    _ "$data_dir" "$marker" 2>&1
}

marker_written() {
  docker exec "$server" test -f "$marker" 2>&1
}

restart_serves() {
  docker restart "$server" >/dev/null || return 1
  wait_ready "$server" 2>&1 || return 1
  as_role myjcard_app "SELECT current_user"
}

hold_reached() {
  local attempt
  for attempt in $(seq 1 120); do
    if grep -q 'running /docker-entrypoint-initdb.d/03z-hold.sh' <<<"$(docker logs "$server_hold" 2>&1)"; then
      return 0
    fi
    sleep 0.25
  done
  printf 'initdb never reached the hold script'
  return 1
}

healthcheck_fails_during_initdb() {
  hold_reached || return 1
  if ! docker exec "$server_hold" pg_isready -q -h "$socket"; then
    printf 'temporary initdb server is not running'
    return 1
  fi
  if docker exec "$server_hold" "${healthcheck_args[@]}" >/dev/null 2>&1; then
    printf 'healthcheck passed while initdb was running'
    return 1
  fi
}

healthcheck_passes_after_initdb() {
  local attempt
  docker exec "$server_hold" touch /tmp/myjcard-release-init
  for attempt in $(seq 1 120); do
    if docker exec "$server_hold" "${healthcheck_args[@]}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.25
  done
  printf 'healthcheck never passed'
  return 1
}

healthcheck_leaves_no_rejection_in_log() {
  local probe logs
  for probe in 1 2 3; do
    docker exec "$server_hold" "${healthcheck_args[@]}" >/dev/null 2>&1 || { printf 'probe %s failed' "$probe"; return 1; }
  done
  logs="$(docker logs "$server_hold" 2>&1)"
  if grep -qF 'pg_hba.conf rejects connection' <<<"$logs"; then
    printf 'healthcheck left a rejection in the log'
    return 1
  fi
  if grep -q 'FATAL' <<<"$logs"; then
    printf 'healthcheck left a FATAL line: %s' "$(grep 'FATAL' <<<"$logs" | head -1)"
    return 1
  fi
}

constraint_errors_hide_values() {
  local value output logs
  value="wp002-constraint-$(random_secret)"
  output="$(as_role myjcard_owner "CREATE TABLE app.wp002_constraints (
    email text UNIQUE, n integer NOT NULL CHECK (n > 0))")" || { printf '%s' "$output"; return 1; }
  output="$(as_role myjcard_app "INSERT INTO app.wp002_constraints (email, n) VALUES (\$1, 1) \\bind $value \\g")" ||
    { printf '%s' "$output"; return 1; }
  output="$(as_role myjcard_app "INSERT INTO app.wp002_constraints (email, n) VALUES (\$1, 1) \\bind $value \\g")" &&
    { printf 'duplicate accepted'; return 1; }
  output="$(as_role myjcard_app "INSERT INTO app.wp002_constraints (email, n) VALUES (\$1, \$2) \\bind $value-check -1 \\g")" &&
    { printf 'check violation accepted'; return 1; }
  output="$(as_role myjcard_app "INSERT INTO app.wp002_constraints (email, n) VALUES (\$1, NULL) \\bind $value-null \\g")" &&
    { printf 'null accepted'; return 1; }
  logs="$(docker logs "$server" 2>&1)"
  local expected
  for expected in 'violates unique constraint' 'violates check constraint' 'violates not-null constraint'; do
    grep -qF "$expected" <<<"$logs" || { printf 'error not logged: %s' "$expected"; return 1; }
  done
  if grep -qF "$value" <<<"$logs"; then
    printf 'bound value found in server log: %s' "$(grep -F "$value" <<<"$logs" | head -1)"
    return 1
  fi
}

loopback_healthcheck_logs_no_rejection_with_explicit_cidr() {
  local logs
  docker exec "$server_files" "${healthcheck_args[@]}" >/dev/null 2>&1 || { printf 'healthcheck failed'; return 1; }
  logs="$(docker logs "$server_files" 2>&1)"
  if grep -q 'user=myjcard_app .*client=127\.0\.0\.1 .*FATAL' <<<"$logs"; then
    printf 'healthcheck was refused by pg_hba'
    return 1
  fi
}

subnet_of() {
  docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$1"
}

wait_for_value() {
  local expected="$1" attempt output
  shift
  for attempt in $(seq 1 240); do
    output="$("$@")" || true
    [ "$output" = "$expected" ] && return 0
    sleep 0.25
  done
  printf "expected '%s', got '%s' after %s attempts" "$expected" "$output" "$attempt"
  return 1
}

open_idle_session() {
  local container="$1" role="$2" sql="$3"
  PGPASSWORD="$(password_of "$role")" docker exec -d -e PGPASSWORD "$container" bash -c '
    { printf "%s;\n" "$3"; exec sleep infinity; } | psql -X -q -w -h "$1" -U "$2" -d myjcard' \
    _ "$server_metrics" "$role" "$sql"
}

sessions_of() {
  superuser_of_metrics_server "SELECT count(*) FROM pg_stat_activity WHERE usename = '$1'"
}

close_sessions_of() {
  superuser_of_metrics_server "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
    WHERE usename = '$1'" >/dev/null || return 1
  wait_for_value 0 sessions_of "$1"
}

metrics_role_cannot_see_sql_of_other_sessions() {
  local sql_marker seen leaked
  sql_marker="wp006-activity-$(random_secret)"
  close_sessions_of myjcard_app || return 1
  open_idle_session "$client" myjcard_app "SELECT '$sql_marker'"
  wait_for_value 1 superuser_of_metrics_server "SELECT count(*) FROM pg_stat_activity
    WHERE usename = 'myjcard_app' AND query LIKE '%$sql_marker%'" || return 1
  seen="$(from_metrics_subnet myjcard_metrics "SELECT query FROM pg_stat_activity
    WHERE usename = 'myjcard_app'")" || true
  leaked="$(from_metrics_subnet myjcard_metrics "SELECT count(*) FROM pg_stat_activity
    WHERE pid <> pg_backend_pid() AND query LIKE '%$sql_marker%'")" || true
  if [ "$seen" != '<insufficient privilege>' ] || [ "$leaked" != 0 ]; then
    printf "query column: '%s', sessions showing the statement: '%s'" "$seen" "$leaked"
    return 1
  fi
  close_sessions_of myjcard_app
}

metrics_role_connection_limit_applies() {
  local limit="$1" index output
  close_sessions_of myjcard_metrics || return 1
  for index in $(seq 1 "$limit"); do
    open_idle_session "$client_metrics" myjcard_metrics "SELECT $index"
  done
  wait_for_value "$limit" sessions_of myjcard_metrics || return 1
  if output="$(from_metrics_subnet myjcard_metrics "SELECT 1")"; then
    printf 'connection %s was accepted' "$((limit + 1))"
    return 1
  fi
  if ! grep -q 'too many connections for role "myjcard_metrics"' <<<"$output"; then
    printf '%s' "$output"
    return 1
  fi
  close_sessions_of myjcard_metrics || return 1
  output="$(from_metrics_subnet myjcard_metrics "SELECT 1")" || { printf '%s' "$output"; return 1; }
}

origins_verdict() {
  docker exec -e PG_ALLOWED_CIDR="$1" -e PG_METRICS_CIDR="$2" "$client" bash -c '
    source /usr/local/lib/myjcard/inputs.sh
    if message="$(require_separate_origins 2>&1)"; then echo separate; else echo "$message"; fi'
}

origins_are_refused_either_way_round() {
  local output
  for output in "$(origins_verdict "$1" "$2")" "$(origins_verdict "$2" "$1")"; do
    if ! grep -q '^error: PG_ALLOWED_CIDR and PG_METRICS_CIDR must not overlap' <<<"$output"; then
      printf '%s' "$output"
      return 1
    fi
  done
}

downgrade_to_volume_without_metrics_role() {
  run_sql "$server_upgrade" "$socket" postgres "$pw_postgres" "
    REVOKE ALL ON DATABASE myjcard FROM myjcard_metrics;
    REVOKE ALL ON FUNCTION pg_ls_waldir() FROM myjcard_metrics;
    DROP ROLE myjcard_metrics;
    GRANT EXECUTE ON FUNCTION lo_creat(int), lo_create(oid), lo_from_bytea(oid, bytea),
      lo_put(oid, bigint, bytea), lowrite(int, bytea), lo_truncate(int, int),
      lo_truncate64(int, bigint) TO PUBLIC" || return 1
  docker exec "$server_upgrade" bash -c 'printf "%s\n" "local all postgres scram-sha-256" \
    "local myjcard all scram-sha-256" "host all postgres all reject" \
    "host myjcard all samenet scram-sha-256" >"$PGDATA/pg_hba.conf"'
  run_sql "$server_upgrade" "$socket" postgres "$pw_postgres" "SELECT pg_reload_conf()" >/dev/null || return 1
  run_sql "$client" "$server_upgrade" myjcard_owner "$pw_myjcard_owner" \
    "CREATE TABLE app.wp006_keep (id int); INSERT INTO app.wp006_keep VALUES (42)"
}

upgraded_server_rejects_metrics_role_over_tcp() {
  local attempt output
  for attempt in $(seq 1 40); do
    output="$(run_sql "$client" "$server_upgrade" myjcard_metrics "$pw_myjcard_metrics" "SELECT 1")" || true
    grep -q 'pg_hba.conf rejects connection' <<<"$output" && return 0
    sleep 0.25
  done
  printf '%s after %s attempts' "$output" "$attempt"
  return 1
}

readme_script() {
  awk -v marker="$1" 'index($0, "<<\047" marker "\047") {inside = 1; next} $0 == marker {inside = 0} inside' \
    "$repo_root/README.md"
}

run_readme_upgrade() {
  local script
  script="$(readme_script UPGRADE)"
  [ -n "$script" ] || { printf 'README has no upgrade script'; return 1; }
  docker exec -i "$server_upgrade" bash -euo pipefail <<<"$script" 2>&1
}

readme_block_with() {
  awk -v text="$1" '/^```sh$/ {inside = 1; block = ""; next}
    /^```$/ {if (inside && index(block, text)) printf "%s", block; inside = 0}
    inside {block = block $0 "\n"}' "$repo_root/README.md"
}

run_readme_block() {
  local container="$1" block="$2"
  [ -n "$block" ] || { printf 'README block not found'; return 1; }
  mkdir -p "$readme_dir/bin" "$readme_dir/work"
  cat >"$readme_dir/bin/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
expected='compose -f compose.dev.yaml exec -T postgres'
[ "${*:1:6}" = "$expected" ] || { echo "unexpected docker command: $*" >&2; exit 64; }
exec "$REAL_DOCKER" exec -i "$README_CONTAINER" "${@:7}"
SHIM
  printf '#!/usr/bin/env bash\necho "${README_DATE:?}"\n' >"$readme_dir/bin/date"
  chmod 0755 "$readme_dir/bin/docker" "$readme_dir/bin/date"
  (
    cd "$readme_dir/work"
    umask 022
    REAL_DOCKER="$(command -v docker)" README_CONTAINER="$container" README_DATE="$readme_date" \
      PATH="$readme_dir/bin:$PATH" bash -c "$block" 2>&1
  )
}

readme_dump() {
  readme_date="$1" run_readme_block "$2" "$(readme_block_with pg_dump)"
}

readme_with_copy() {
  local block
  block="$(readme_block_with "pg_restore $3")"
  readme_date=unused run_readme_block "$1" "${block//myjcard-YYYYMMDDTHHMMSSZ.dump/myjcard-$2.dump}"
}

readme_restore() {
  readme_with_copy "$1" "$2" "-w --clean"
}

readme_check() {
  readme_with_copy "$1" "$2" "-f /dev/null"
}

readme_check_refuses_incomplete_copies() {
  local size missing output copy="$readme_dir/work/myjcard-cut.dump"
  size="$(wc -c <"$readme_dir/work/myjcard-first.dump")"
  for missing in 1 100 "$((size / 2))" all; do
    : >"$copy"
    [ "$missing" = all ] || head -c "$((size - missing))" "$readme_dir/work/myjcard-first.dump" >"$copy"
    if output="$(readme_check "$server_upgrade" cut)"; then
      printf 'accepted a copy with %s bytes missing' "$missing"
      return 1
    fi
    grep -q 'pg_restore: error' <<<"$output" || { printf '%s' "$output"; return 1; }
    [ ! -e "$copy.sha256" ] || { printf 'saved the checksum of an incomplete copy'; return 1; }
  done
}

readme_checks_copy_before_update() {
  awk '/pg_restore -f \/dev\/null </ {check = NR} /^docker compose .*UPGRADE/ {upgrade = NR}
    END {exit !(check && check < upgrade)}' "$repo_root/README.md"
}

readme_reset() {
  rm -f "$readme_dir/reset"
  mkdir -p "$readme_dir/bin"
  printf '#!/usr/bin/env bash\necho "$*" >"%s"\n' "$readme_dir/reset" >"$readme_dir/bin/just"
  chmod 0755 "$readme_dir/bin/just"
  readme_date=unused run_readme_block "$server_upgrade" \
    "$(readme_block_with "just reset" | sed "s/myjcard-YYYYMMDDTHHMMSSZ/myjcard-$1/g")"
}

readme_reset_runs_for_an_intact_copy() {
  readme_reset first || return 1
  [ "$(cat "$readme_dir/reset")" = reset ]
}

change_one_byte() {
  local byte
  byte="$(od -An -tu1 -j "$2" -N 1 "$1" | tr -d ' ')"
  printf "\\$(printf '%03o' "$(((byte + 1) % 60))")" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

reset_is_refused() {
  local output
  if output="$(readme_reset "$1")"; then
    printf 'reset with an unverified copy: %s' "$output"
    return 1
  fi
  [ ! -e "$readme_dir/reset" ] || { printf 'reset ran'; return 1; }
  [ "$output" != 'README block not found' ] || { printf '%s' "$output"; return 1; }
}

readme_reset_refuses_a_copy_with_one_changed_byte() {
  local copy="$readme_dir/work/myjcard-altered.dump" seconds_of_creation=13 saved
  cp "$readme_dir/work/myjcard-first.dump" "$copy"
  readme_check "$server_upgrade" altered || return 1
  saved="$(cat "$copy.sha256")"
  change_one_byte "$copy" "$seconds_of_creation"
  ! cmp -s "$copy" "$readme_dir/work/myjcard-first.dump" || { printf 'the copy did not change'; return 1; }
  docker exec -i "$server_upgrade" pg_restore -f /dev/null <"$copy" 2>&1 ||
    { printf 'pg_restore already refuses this change'; return 1; }
  reset_is_refused altered || return 1
  if readme_check "$server_upgrade" altered >/dev/null; then
    printf 'the check replaced a saved checksum'
    return 1
  fi
  [ "$(cat "$copy.sha256")" = "$saved" ] || { printf 'the saved checksum changed'; return 1; }
  reset_is_refused altered
}

readme_reset_refuses_a_copy_without_checksum() {
  cp "$readme_dir/work/myjcard-first.dump" "$readme_dir/work/myjcard-unchecked.dump"
  reset_is_refused unchecked
}

dump_checksum() {
  cksum <"$readme_dir/work/myjcard-$1.dump"
}

dump_lists_kept_table() {
  docker exec -i "$server_upgrade" pg_restore -l <"$readme_dir/work/myjcard-$1.dump" |
    grep -c 'TABLE DATA app wp006_keep'
}

dump_permissions() {
  find "$readme_dir/work" -name '*.dump' -perm 600 | wc -l | tr -d ' '
}

failed_restore_changes_nothing() {
  local output
  head -c 3000 "$readme_dir/work/myjcard-first.dump" >"$readme_dir/work/myjcard-truncated.dump"
  if output="$(readme_restore "$server_upgrade" truncated)"; then
    printf 'restored a truncated dump: %s' "$output"
    return 1
  fi
  grep -q 'pg_restore: error' <<<"$output" || { printf '%s' "$output"; return 1; }
  run_sql "$client" "$server_upgrade" myjcard_app "$pw_myjcard_app" "SELECT id FROM app.wp006_keep"
}

readme_suggests_dump_before_upgrade() {
  awk "/<<'DUMP'/ {dump = NR} /<<'UPGRADE'/ {upgrade = NR}
    END {exit !(dump && upgrade && dump < upgrade)}" "$repo_root/README.md"
}

sort_of_megabytes() {
  printf '%s' "SELECT count(pad) FROM (SELECT lpad(g::text, 1000) COLLATE \"C\" AS pad
    FROM (SELECT generate_series(1, $1 * 1000) AS g) AS numbers ORDER BY pad OFFSET 0) AS sorted"
}

metrics_sort_below_limit_spills_to_disk() {
  local plan
  plan="$(from_metrics_subnet myjcard_metrics "EXPLAIN (ANALYZE, COSTS OFF) $(sort_of_megabytes 30)")" ||
    { printf '%s' "$plan"; return 1; }
  grep -Eq 'Disk: [0-9]+kB' <<<"$plan" || { printf '%s' "$plan"; return 1; }
}

metrics_login_with_unlimited_temp_files() {
  PGPASSWORD="$pw_myjcard_metrics" docker exec -e PGPASSWORD -e PGOPTIONS='-c temp_file_limit=-1' \
    "$client_metrics" psql -X -q -w -tA -h "$server_metrics" -U myjcard_metrics -d myjcard -c 'SELECT 1' 2>&1
}

no_secret_in_logs() {
  local logs role
  logs="$(docker logs "$server" 2>&1; docker logs "$server_files" 2>&1; docker logs "$server_metrics" 2>&1)"
  for role in $roles; do
    if grep -qF "$(password_of "$role")" <<<"$logs"; then
      printf 'password of %s found in logs' "$role"
      return 1
    fi
  done
}

start_with_dummy_passwords() {
  local name="$1"
  shift
  docker run -d --name "$name" --network "$network" \
    -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
    -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e MYJCARD_METRICS_PASSWORD=x "$@" "$image" >/dev/null
}

host_rules_of() {
  run_sql "$1" "$socket" postgres x "SELECT string_agg(format('%s %s %s %s %s %s', type,
    array_to_string(database, ','), array_to_string(user_name, ','), address, netmask, auth_method),
    '|' ORDER BY rule_number) FROM pg_hba_file_rules WHERE type = 'host'"
}

slow_bind_parameter_not_logged() {
  local marker output
  marker="wp002-bind-$(random_secret)"
  output="$(as_role myjcard_app "SELECT length(\$1::text) FROM pg_sleep(0.3) \\bind $marker \\g")" || {
    printf '%s' "$output"
    return 1
  }
  local logs
  logs="$(docker logs "$server" 2>&1)"
  if ! grep -qF 'FROM pg_sleep(0.3)' <<<"$logs"; then
    printf 'slow statement was not logged'
    return 1
  fi
  if grep -qF "$marker" <<<"$logs"; then
    printf 'bind parameter value found in server log'
    return 1
  fi
}

compose_config() {
  cp "$repo_root/compose.dev.yaml" "$compose_dir/compose.dev.yaml"
  cp "$repo_root/.env.example" "$compose_dir/.env"
  ln -s "$repo_root/image" "$compose_dir/image"
  docker compose -f "$compose_dir/compose.dev.yaml" config --format json 2>&1 | tr -s ' \n' ' '
}

compose_contains() {
  grep -qF "$1" <<<"$compose_rendered" || { printf 'compose config lacks: %s' "$1"; return 1; }
}

mount_destinations() {
  docker inspect -f '{{range .Mounts}}{{.Destination}}{{end}}' "$server"
}

image_user() {
  docker image inspect -f '{{.Config.User}}' "$image"
}

image_has_no_gosu() {
  local found
  found="$(docker run --rm --network none --user 0:0 --entrypoint find "$image" / -xdev -name 'gosu*')" || return 1
  [ -z "$found" ] || { printf '%s' "$found"; return 1; }
}

from_is_pinned() {
  grep -Eq '^FROM postgres:18@sha256:[0-9a-f]{64}$' "$repo_root/image/Dockerfile"
}

rerun_initdb_scripts() {
  PGPASSWORD="$pw_postgres" docker exec -e PGPASSWORD "$server" bash -euo pipefail -c '
    for f in /docker-entrypoint-initdb.d/*; do
      case "$f" in
        *.sh) "$f" ;;
        *.sql) psql -X -q -w -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d myjcard -f "$f" ;;
      esac
    done' 2>&1
}

dump_as_backup() {
  PGPASSWORD="$pw_myjcard_backup" docker exec -e PGPASSWORD "$client" bash -euo pipefail -c '
    pg_dump -w -Fc -h "$1" -U myjcard_backup -d myjcard -f /tmp/myjcard.dump
    pg_restore -l /tmp/myjcard.dump | grep -c "TABLE DATA app wp002_probe"' _ "$server" 2>&1
}

fingerprint_sql="
SELECT md5(string_agg(item, '|' ORDER BY item)) FROM (
  SELECT format('role %s %s %s %s %s %s %s %s', rolname, rolcanlogin, rolsuper, rolinherit,
    rolcreatedb, rolcreaterole, rolreplication, rolbypassrls)
  FROM pg_roles WHERE rolname LIKE 'myjcard%'
  UNION ALL
  SELECT format('limits %s %s %s', rolname, rolconnlimit, rolconfig)
  FROM pg_roles WHERE rolname LIKE 'myjcard%'
  UNION ALL
  SELECT format('fn %s %s', oid::regprocedure, proacl) FROM pg_proc
  WHERE proname = 'pg_ls_waldir' OR prosrc LIKE 'be\_lo%'
  UNION ALL
  SELECT format('member %s %s', member::regrole, roleid::regrole) FROM pg_auth_members
  UNION ALL
  SELECT format('db %s %s %s', datname, datdba::regrole, datacl) FROM pg_database
  UNION ALL
  SELECT format('ns %s %s %s', nspname, nspowner::regrole, nspacl) FROM pg_namespace
  UNION ALL
  SELECT format('defacl %s %s %s %s', defaclrole::regrole, defaclnamespace::regnamespace,
    defaclobjtype, defaclacl) FROM pg_default_acl
  UNION ALL
  SELECT format('ext %s %s %s', extname, extversion, extnamespace::regnamespace) FROM pg_extension
  UNION ALL
  SELECT format('hba %s %s %s %s %s', type, database, user_name, address, auth_method)
  FROM pg_hba_file_rules
) AS state (item)"

docker network create "$network" >/dev/null
docker run -d --name "$client" --network "$network" --entrypoint sleep "$image" infinity >/dev/null

POSTGRES_PASSWORD="$pw_postgres" \
  MYJCARD_OWNER_PASSWORD="$pw_myjcard_owner" \
  MYJCARD_APP_PASSWORD="$pw_myjcard_app" \
  MYJCARD_RO_PASSWORD="$pw_myjcard_ro" \
  MYJCARD_BACKUP_PASSWORD="$pw_myjcard_backup" \
  MYJCARD_METRICS_PASSWORD="$pw_myjcard_metrics" \
  docker run -d --name "$server" --network "$network" \
  -e POSTGRES_PASSWORD -e MYJCARD_OWNER_PASSWORD -e MYJCARD_APP_PASSWORD \
  -e MYJCARD_RO_PASSWORD -e MYJCARD_BACKUP_PASSWORD -e MYJCARD_METRICS_PASSWORD "$image" >/dev/null

docker network create "$metrics_network" >/dev/null
docker run -d --name "$client_metrics" --network "$metrics_network" --entrypoint sleep "$image" infinity >/dev/null
backend_subnet="$(subnet_of "$network")"
metrics_subnet="$(subnet_of "$metrics_network")"
POSTGRES_PASSWORD="$pw_postgres" \
  MYJCARD_OWNER_PASSWORD="$pw_myjcard_owner" \
  MYJCARD_APP_PASSWORD="$pw_myjcard_app" \
  MYJCARD_RO_PASSWORD="$pw_myjcard_ro" \
  MYJCARD_BACKUP_PASSWORD="$pw_myjcard_backup" \
  MYJCARD_METRICS_PASSWORD="$pw_myjcard_metrics" \
  docker create --name "$server_metrics" --network "$network" \
  -e POSTGRES_PASSWORD -e MYJCARD_OWNER_PASSWORD -e MYJCARD_APP_PASSWORD \
  -e MYJCARD_RO_PASSWORD -e MYJCARD_BACKUP_PASSWORD -e MYJCARD_METRICS_PASSWORD \
  -e PG_ALLOWED_CIDR="$backend_subnet" -e PG_METRICS_CIDR="$metrics_subnet" "$image" >/dev/null
docker network connect "$metrics_network" "$server_metrics"
docker start "$server_metrics" >/dev/null

for role in $roles; do
  printf '%s\n' "$(password_of "$role")" >"$secrets_dir/$role"
done
chmod 0755 "$secrets_dir"
chmod 0644 "$secrets_dir"/*
docker create --name "$server_files" --network "$network" \
  -e POSTGRES_PASSWORD_FILE=/tmp/secrets/postgres \
  -e MYJCARD_OWNER_PASSWORD_FILE=/tmp/secrets/myjcard_owner \
  -e MYJCARD_APP_PASSWORD_FILE=/tmp/secrets/myjcard_app \
  -e MYJCARD_RO_PASSWORD_FILE=/tmp/secrets/myjcard_ro \
  -e MYJCARD_BACKUP_PASSWORD_FILE=/tmp/secrets/myjcard_backup \
  -e MYJCARD_METRICS_PASSWORD_FILE=/tmp/secrets/myjcard_metrics \
  -e PG_ALLOWED_CIDR=192.0.2.0/24 "$image" >/dev/null
docker cp -q "$secrets_dir/." "$server_files:/tmp/secrets"
docker start "$server_files" >/dev/null

docker run -d --name "$server_missing" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_BACKUP_PASSWORD=x -e MYJCARD_METRICS_PASSWORD=x "$image" >/dev/null

docker run -d --name "$server_missing_metrics" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x "$image" >/dev/null

for metrics_case in "${metrics_cidr_cases[@]}"; do
  start_with_dummy_passwords "$run_id-metrics-${metrics_case%%=*}" \
    -e PG_ALLOWED_CIDR=192.0.2.0/24 -e "PG_METRICS_CIDR=${metrics_case#*=}"
done

for metrics_case in "${origin_conflict_cases[@]}"; do
  origins="${metrics_case#*=}"
  start_with_dummy_passwords "$run_id-origins-${metrics_case%%=*}" \
    -e "PG_ALLOWED_CIDR=${origins%;*}" -e "PG_METRICS_CIDR=${origins#*;}"
done

POSTGRES_PASSWORD="$pw_postgres" \
  MYJCARD_OWNER_PASSWORD="$pw_myjcard_owner" \
  MYJCARD_APP_PASSWORD="$pw_myjcard_app" \
  MYJCARD_RO_PASSWORD="$pw_myjcard_ro" \
  MYJCARD_BACKUP_PASSWORD="$pw_myjcard_backup" \
  MYJCARD_METRICS_PASSWORD="$pw_myjcard_metrics" \
  docker run -d --name "$server_upgrade" --network "$network" \
  -e POSTGRES_PASSWORD -e MYJCARD_OWNER_PASSWORD -e MYJCARD_APP_PASSWORD \
  -e MYJCARD_RO_PASSWORD -e MYJCARD_BACKUP_PASSWORD -e MYJCARD_METRICS_PASSWORD "$image" >/dev/null

start_with_dummy_passwords "$server_root" --user 0:0
start_with_dummy_passwords "$server_open" -e PG_ALLOWED_CIDR=0.0.0.0/0
start_with_dummy_passwords "$server_admin" -e POSTGRES_USER=admin
start_with_dummy_passwords "$server_cidr_all" -e PG_ALLOWED_CIDR=all
start_with_dummy_passwords "$server_cidr_inject" -e "PG_ALLOWED_CIDR=10.0.0.0/8 trust"
start_with_dummy_passwords "$server_cidr_bad_ip" -e PG_ALLOWED_CIDR=999.0.0.0/8
start_with_dummy_passwords "$server_samehost" -e PG_ALLOWED_CIDR=samehost
start_with_dummy_passwords "$server_ipv6" -e PG_ALLOWED_CIDR=fd00:db8::/64 -e PG_METRICS_CIDR=fd00:db9::/64
start_with_dummy_passwords "$server_cidr_leading_zero" -e PG_ALLOWED_CIDR=010.0.0.0/8
start_with_dummy_passwords "$server_ipv6_colon" -e PG_ALLOWED_CIDR=:/1
start_with_dummy_passwords "$server_ipv6_nine_groups" -e PG_ALLOWED_CIDR=1:2:3:4:5:6:7:8:9/64

printf '%s\n' '#!/usr/bin/env bash' 'until [ -e /tmp/myjcard-release-init ]; do sleep 0.1; done' \
  >"$hold_dir/03z-hold.sh"
chmod 0755 "$hold_dir" "$hold_dir/03z-hold.sh"
docker create --name "$server_hold" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e MYJCARD_METRICS_PASSWORD=x "$image" >/dev/null
docker cp -q "$hold_dir/03z-hold.sh" "$server_hold:/docker-entrypoint-initdb.d/03z-hold.sh"
docker start "$server_hold" >/dev/null

docker volume create "$half_volume" >/dev/null
docker run -d --name "$half_seed" --network "$network" -v "$half_volume:/var/lib/postgresql" \
  --entrypoint docker-entrypoint.sh \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e MYJCARD_METRICS_PASSWORD=x -e PG_ALLOWED_CIDR=0.0.0.0/0 \
  "$image" postgres -c config_file=/etc/postgresql/postgresql.conf >/dev/null

docker run -d --name "$server_both" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_OWNER_PASSWORD_FILE=/etc/hostname \
  -e MYJCARD_APP_PASSWORD=x -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e MYJCARD_METRICS_PASSWORD=x "$image" >/dev/null

wait_ready "$server"
wait_ready "$server_files"
wait_ready "$server_metrics"
expect_ok ac4_healthcheck_fails_while_initdb_runs healthcheck_fails_during_initdb
expect_ok ac4_healthcheck_passes_after_initdb healthcheck_passes_after_initdb
expect_ok ac4_healthcheck_leaves_no_rejection_in_log healthcheck_leaves_no_rejection_in_log
wait_ready "$server_samehost"
wait_ready "$server_ipv6"

expect_ok ac1_dockerfile_from_official_postgres_18_by_digest from_is_pinned
expect_ok wp007_image_ships_no_gosu image_has_no_gosu
expect_ok wp007_start_as_root_is_refused init_aborts "$server_root" "error: run this image as the postgres user"
expect_ok wp007_start_as_root_stays_down stays_down_after_restart "$server_root" "error: run this image as the postgres user"
expect_value ac1_server_major_version_is_18 18 \
  as_superuser "SELECT current_setting('server_version_num')::int / 10000"
expect_value ac1_volume_mounted_at_var_lib_postgresql /var/lib/postgresql mount_destinations
expect_value ac1_data_directory_inside_volume /var/lib/postgresql/18/docker \
  as_superuser "SHOW data_directory"
expect_value ac1_image_runs_as_non_root_postgres_user postgres image_user
expect_value ac1_server_settings_of_6_9_and_17_10 \
  "512MB,1536MB,16MB,50,250ms,stderr,pg_stat_statements,scram-sha-256" \
  as_superuser "SELECT concat_ws(',', current_setting('shared_buffers'),
    current_setting('effective_cache_size'), current_setting('work_mem'),
    current_setting('max_connections'), current_setting('log_min_duration_statement'),
    current_setting('log_destination'), current_setting('shared_preload_libraries'),
    current_setting('password_encryption'))"

fingerprint_before="$(as_superuser "$fingerprint_sql")" || fingerprint_before=unavailable
expect_ok ac2_initdb_scripts_rerun_without_error rerun_initdb_scripts
expect_value ac2_initdb_scripts_are_idempotent "$fingerprint_before" as_superuser "$fingerprint_sql"

expect_value ac2_roles_login_without_elevated_attributes \
  "myjcard_app:100000,myjcard_backup:100000,myjcard_metrics:100000,myjcard_owner:100000,myjcard_ro:100000" \
  as_superuser "SELECT string_agg(format('%s:%s%s%s%s%s%s', rolname, rolcanlogin::int,
    rolsuper::int, rolcreatedb::int, rolcreaterole::int, rolreplication::int, rolbypassrls::int),
    ',' ORDER BY rolname) FROM pg_roles WHERE rolname LIKE 'myjcard%'"
expect_value ac2_passwords_stored_as_scram 6 \
  as_superuser "SELECT count(*) FROM pg_authid WHERE rolname IN ('postgres', 'myjcard_owner',
    'myjcard_app', 'myjcard_ro', 'myjcard_backup', 'myjcard_metrics') AND rolpassword LIKE 'SCRAM-SHA-256\$%'"
expect_value ac2_only_backup_is_member_of_pg_read_all_data "myjcard_backup>pg_read_all_data" \
  as_superuser "SELECT string_agg(format('%s>%s', member::regrole, roleid::regrole), ',')
    FROM pg_auth_members WHERE member::regrole::text LIKE 'myjcard%'"
expect_value ac2_database_myjcard_exists_owned_by_postgres postgres \
  as_superuser "SELECT datdba::regrole FROM pg_database WHERE datname = 'myjcard'"
expect_value ac2_database_myjcard_acl_is_exact \
  "myjcard_app=c/postgres,myjcard_backup=c/postgres,myjcard_metrics=c/postgres,myjcard_owner=c/postgres,myjcard_ro=c/postgres,postgres=CTc/postgres" \
  as_superuser "SELECT array_to_string(ARRAY(SELECT item::text FROM unnest(datacl) AS acl (item)
    ORDER BY 1), ',') FROM pg_database WHERE datname = 'myjcard'"
expect_ok ac2_initdb_writes_completion_marker marker_written
expect_value ac2_only_myjcard_roles_can_connect "t,t,t,t,t,f,f" \
  as_superuser "SELECT concat_ws(',', has_database_privilege('myjcard_owner', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_app', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_ro', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_backup', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_metrics', 'myjcard', 'CONNECT'),
    has_database_privilege('public', 'myjcard', 'CONNECT'),
    has_database_privilege('public', 'myjcard', 'TEMPORARY'))"
expect_value ac2_schema_app_owned_by_myjcard_owner myjcard_owner \
  as_superuser "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'app'"
expect_value ac2_extensions_of_6_1_installed "citext,ltree,pg_stat_statements,pg_trgm" \
  as_superuser "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension
    WHERE extname <> 'plpgsql'"
expect_value ac2_default_privileges_of_17_3 "S:myjcard_app=rU/myjcard_owner,r:myjcard_app=arwd/myjcard_owner" \
  as_superuser "SELECT string_agg(format('%s:%s', defaclobjtype, array_to_string(defaclacl, ' ')),
    ',' ORDER BY defaclobjtype) FROM pg_default_acl
    WHERE defaclrole = 'myjcard_owner'::regrole AND defaclnamespace = 'app'::regnamespace"
expect_value ac2_schema_app_usage_for_app_and_ro_only "t,t,f,f,f" \
  as_superuser "SELECT concat_ws(',', has_schema_privilege('myjcard_app', 'app', 'USAGE'),
    has_schema_privilege('myjcard_ro', 'app', 'USAGE'),
    has_schema_privilege('myjcard_backup', 'app', 'CREATE'),
    has_schema_privilege('myjcard_metrics', 'app', 'USAGE'),
    has_schema_privilege('public', 'app', 'USAGE'))"
expect_value ac2_public_cannot_create_in_public_schema f \
  as_superuser "SELECT has_schema_privilege('public', 'public', 'CREATE')"
for role in $roles; do
  expect_value "ac2_${role}_password_read_from_file" "$role" \
    run_sql "$server_files" "$socket" "$role" "$(password_of "$role")" "SELECT current_user"
done
expect_ok ac2_missing_password_aborts_before_initdb aborts_before_initdb "$server_missing" MYJCARD_RO_PASSWORD
expect_ok ac2_missing_password_stays_down_after_restart \
  stays_down_after_restart "$server_missing" MYJCARD_RO_PASSWORD
expect_ok ac2_password_and_file_together_abort_before_initdb \
  aborts_before_initdb "$server_both" "mutually exclusive"
expect_ok ac2_password_and_file_together_stay_down_after_restart \
  stays_down_after_restart "$server_both" "mutually exclusive"
expect_ok ac2_bypassed_validation_leaves_half_initialised_volume init_aborts "$half_seed" PG_ALLOWED_CIDR
expect_ok ac2_half_initialised_volume_precondition half_volume_has_permissive_cluster
start_with_dummy_passwords "$server_half" -v "$half_volume:/var/lib/postgresql"
expect_ok ac2_half_initialised_volume_refused init_aborts "$server_half" "not fully initialised"
expect_ok ac2_half_initialised_volume_stays_down_after_restart \
  stays_down_after_restart "$server_half" "not fully initialised"

expect_value ac3_pg_hba_scram_only_with_default_samenet \
  "local all postgres  scram-sha-256|local myjcard all  scram-sha-256|host all postgres all reject|host all myjcard_metrics all reject|host myjcard myjcard_app 127.0.0.1 scram-sha-256|host myjcard myjcard_app ::1 scram-sha-256|host myjcard all samenet scram-sha-256" \
  as_superuser "SELECT string_agg(format('%s %s %s %s %s', type, array_to_string(database, ','),
    array_to_string(user_name, ','), coalesce(address, ''), auth_method), '|' ORDER BY rule_number)
    FROM pg_hba_file_rules"
expect_value ac3_pg_hba_uses_pg_allowed_cidr "host myjcard all 192.0.2.0 255.255.255.0 scram-sha-256" \
  run_sql "$server_files" "$socket" postgres "$pw_postgres" "SELECT format('%s %s %s %s %s %s',
    type, array_to_string(database, ','), array_to_string(user_name, ','), address, netmask,
    auth_method) FROM pg_hba_file_rules WHERE type = 'host' AND user_name = '{all}'"
expect_error ac3_client_outside_pg_allowed_cidr_rejected "no pg_hba.conf entry" \
  run_sql "$client" "$server_files" myjcard_app "$pw_myjcard_app" "SELECT 1"
expect_value ac3_app_logs_in_over_network_with_scram myjcard_app as_role myjcard_app "SELECT current_user"
expect_error ac3_wrong_password_rejected "password authentication failed" \
  run_sql "$client" "$server" myjcard_app wrong-password "SELECT 1"
expect_error ac3_superuser_rejected_over_network "pg_hba.conf rejects connection" \
  run_sql "$client" "$server" postgres "$pw_postgres" "SELECT 1"
expect_error ac3_local_socket_requires_password "no password supplied|password authentication failed" \
  run_sql "$server" "$socket" postgres "" "SELECT 1"
expect_ok ac3_open_cidr_aborts_before_initdb aborts_before_initdb "$server_open" PG_ALLOWED_CIDR
expect_ok ac3_open_cidr_stays_down_after_restart stays_down_after_restart "$server_open" PG_ALLOWED_CIDR
expect_ok ac3_keyword_all_cidr_aborts_before_initdb aborts_before_initdb "$server_cidr_all" PG_ALLOWED_CIDR
expect_ok ac3_keyword_all_cidr_stays_down_after_restart stays_down_after_restart "$server_cidr_all" PG_ALLOWED_CIDR
expect_ok ac3_cidr_with_extra_tokens_aborts_before_initdb aborts_before_initdb "$server_cidr_inject" PG_ALLOWED_CIDR
expect_ok ac3_cidr_with_extra_tokens_stays_down_after_restart stays_down_after_restart "$server_cidr_inject" PG_ALLOWED_CIDR
expect_ok ac3_invalid_ip_cidr_aborts_before_initdb aborts_before_initdb "$server_cidr_bad_ip" PG_ALLOWED_CIDR
expect_ok ac3_invalid_ip_cidr_stays_down_after_restart stays_down_after_restart "$server_cidr_bad_ip" PG_ALLOWED_CIDR
expect_ok ac3_leading_zero_octet_cidr_aborts_before_initdb aborts_before_initdb "$server_cidr_leading_zero" PG_ALLOWED_CIDR
expect_ok ac3_leading_zero_octet_cidr_stays_down_after_restart stays_down_after_restart "$server_cidr_leading_zero" PG_ALLOWED_CIDR
expect_ok ac3_ipv6_single_colon_cidr_aborts_before_initdb aborts_before_initdb "$server_ipv6_colon" PG_ALLOWED_CIDR
expect_ok ac3_ipv6_single_colon_cidr_stays_down_after_restart stays_down_after_restart "$server_ipv6_colon" PG_ALLOWED_CIDR
expect_ok ac3_ipv6_nine_groups_cidr_aborts_before_initdb aborts_before_initdb "$server_ipv6_nine_groups" PG_ALLOWED_CIDR
expect_ok ac3_ipv6_nine_groups_cidr_stays_down_after_restart stays_down_after_restart "$server_ipv6_nine_groups" PG_ALLOWED_CIDR
expect_value ac3_samehost_cidr_accepted "host all postgres all  reject|host all myjcard_metrics all  reject|host myjcard myjcard_app 127.0.0.1 255.255.255.255 scram-sha-256|host myjcard myjcard_app ::1 ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff scram-sha-256|host myjcard all samehost  scram-sha-256" \
  host_rules_of "$server_samehost"
expect_error ac3_samehost_rejects_other_containers "no pg_hba.conf entry" \
  run_sql "$client" "$server_samehost" myjcard_app x "SELECT 1"
expect_value ac3_ipv6_cidr_accepted \
  "host all postgres all  reject|host myjcard myjcard_metrics fd00:db9:: ffff:ffff:ffff:ffff:: scram-sha-256|host all myjcard_metrics all  reject|host myjcard myjcard_app 127.0.0.1 255.255.255.255 scram-sha-256|host myjcard myjcard_app ::1 ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff scram-sha-256|host myjcard all fd00:db8:: ffff:ffff:ffff:ffff:: scram-sha-256" \
  host_rules_of "$server_ipv6"
expect_ok ac3_non_postgres_superuser_aborts_before_initdb aborts_before_initdb "$server_admin" POSTGRES_USER
expect_ok ac3_non_postgres_superuser_stays_down_after_restart \
  stays_down_after_restart "$server_admin" POSTGRES_USER
for role in myjcard_owner myjcard_app myjcard_ro myjcard_backup; do
  for database in postgres template1; do
    expect_error "ac3_${role}_cannot_connect_to_${database}_over_tcp" "no pg_hba.conf entry" \
      run_sql "$client" "$server" "$role" "$(password_of "$role")" "SELECT 1" "$database"
    expect_error "ac3_${role}_cannot_connect_to_${database}_over_socket" "no pg_hba.conf entry" \
      run_sql "$server" "$socket" "$role" "$(password_of "$role")" "SELECT 1" "$database"
  done
done

for database in postgres template1; do
  expect_error "wp006_metrics_cannot_connect_to_${database}_from_metrics_subnet" "pg_hba.conf rejects connection" \
    from_metrics_subnet myjcard_metrics "SELECT 1" "$database"
  expect_error "wp006_metrics_cannot_connect_to_${database}_over_socket" "no pg_hba.conf entry" \
    run_sql "$server_metrics" "$socket" myjcard_metrics "$pw_myjcard_metrics" "SELECT 1" "$database"
done

expect_ok wp006_missing_metrics_password_aborts_before_initdb \
  aborts_before_initdb "$server_missing_metrics" MYJCARD_METRICS_PASSWORD
expect_ok wp006_missing_metrics_password_stays_down_after_restart \
  stays_down_after_restart "$server_missing_metrics" MYJCARD_METRICS_PASSWORD
for metrics_case in "${metrics_cidr_cases[@]}"; do
  case_name="${metrics_case%%=*}"
  expect_ok "wp006_metrics_cidr_${case_name//-/_}_aborts_before_initdb" \
    aborts_before_initdb "$run_id-metrics-$case_name" "error: PG_METRICS_CIDR must"
  expect_ok "wp006_metrics_cidr_${case_name//-/_}_stays_down_after_restart" \
    stays_down_after_restart "$run_id-metrics-$case_name" "error: PG_METRICS_CIDR must"
done

for metrics_case in "${origin_conflict_cases[@]}"; do
  case_name="${metrics_case%%=*}"
  case "$case_name" in
    *same-ip*) message="error: PG_ALLOWED_CIDR and PG_METRICS_CIDR must not overlap" ;;
    *) message="error: PG_ALLOWED_CIDR must be one valid CIDR when PG_METRICS_CIDR is set" ;;
  esac
  expect_ok "scr025_origins_${case_name//-/_}_abort_before_initdb" \
    aborts_before_initdb "$run_id-origins-$case_name" "$message"
  expect_ok "scr025_origins_${case_name//-/_}_stay_down_after_restart" \
    stays_down_after_restart "$run_id-origins-$case_name" "$message"
done
for origins in "10.77.0.0/16 10.77.9.0/24" "10.77.9.9/16 10.77.0.0/24" "10.0.0.0/7 11.255.0.0/16" \
  "10.0.0.128/25 10.0.0.200/32" "128.0.0.0/1 200.1.2.0/24" "fd00::/8 fd12:3456::/48" \
  "fd00:db8::/33 fd00:db8:7fff::1/128" "::/1 ::1/128" "1:2:3:4:5:6:7:7/128 1:2:3:4:5:6:7:0/125" \
  "FD00:DB8::/64 fd00:0db8:0:0:1::/80"; do
  expect_ok "scr025_overlap_refused_${origins// /_and_}" \
    origins_are_refused_either_way_round "${origins% *}" "${origins#* }"
done
for origins in "10.77.0.0/24 10.77.1.0/24" "10.0.0.0/9 10.128.0.0/9" "10.0.0.0/25 10.0.0.128/25" \
  "10.0.0.1/32 10.0.0.2/32" "fd00:db8::/64 fd00:db8:0:1::/64" "fd00:db8::/33 fd00:db8:8000::/33" \
  "::1/128 ::2/128" "10.0.0.0/8 a00::/8"; do
  expect_value "scr025_separate_origins_accepted_${origins// /_and_}" separate \
    origins_verdict "${origins% *}" "${origins#* }"
done
for allowed in "" samenet samehost 10.77.0.0/16; do
  expect_value "scr025_${allowed:-default}_accepted_without_metrics_cidr" separate origins_verdict "$allowed" ""
done

expect_value wp006_metrics_logs_in_from_metrics_subnet myjcard_metrics \
  from_metrics_subnet myjcard_metrics "SELECT current_user"
expect_error wp006_metrics_wrong_password_rejected_from_metrics_subnet "password authentication failed" \
  run_sql "$client_metrics" "$server_metrics" myjcard_metrics wrong-password "SELECT 1"
expect_error wp006_metrics_rejected_from_backend_subnet "pg_hba.conf rejects connection" \
  from_backend myjcard_metrics "SELECT 1"
expect_error wp006_metrics_rejected_from_loopback "pg_hba.conf rejects connection" \
  run_sql "$server_metrics" 127.0.0.1 myjcard_metrics "$pw_myjcard_metrics" "SELECT 1"
expect_error wp006_metrics_rejected_from_samenet_without_metrics_cidr "pg_hba.conf rejects connection" \
  as_role myjcard_metrics "SELECT 1"
expect_error wp006_metrics_rejected_from_loopback_without_metrics_cidr "pg_hba.conf rejects connection" \
  run_sql "$server" 127.0.0.1 myjcard_metrics "$pw_myjcard_metrics" "SELECT 1"
for role in myjcard_owner myjcard_app myjcard_ro myjcard_backup; do
  expect_value "wp006_${role}_logs_in_from_backend_subnet" "$role" from_backend "$role" "SELECT current_user"
  expect_error "wp006_${role}_refused_from_metrics_subnet" "no pg_hba.conf entry" \
    from_metrics_subnet "$role" "SELECT 1"
done
expect_error wp006_superuser_rejected_from_metrics_subnet "pg_hba.conf rejects connection" \
  from_metrics_subnet postgres "SELECT 1"
expect_error wp006_superuser_rejected_from_loopback "pg_hba.conf rejects connection" \
  run_sql "$server_metrics" 127.0.0.1 postgres "$pw_postgres" "SELECT 1"
for loopback in 127.0.0.1 ::1; do
  expect_value "wp006_app_logs_in_from_loopback_${loopback}_with_explicit_cidr" myjcard_app \
    run_sql "$server_files" "$loopback" myjcard_app "$pw_myjcard_app" "SELECT current_user"
done
for role in myjcard_owner myjcard_ro myjcard_backup; do
  expect_error "wp006_${role}_refused_from_loopback_with_explicit_cidr" "no pg_hba.conf entry" \
    run_sql "$server_files" 127.0.0.1 "$role" "$(password_of "$role")" "SELECT 1"
done
expect_ok wp006_healthcheck_is_not_refused_with_explicit_cidr \
  loopback_healthcheck_logs_no_rejection_with_explicit_cidr

expect_ok wp006_owner_creates_probe_table from_backend myjcard_owner \
  "CREATE TABLE app.wp006_probe (id int); INSERT INTO app.wp006_probe VALUES (1);
   CREATE VIEW app.wp006_probe_stats AS SELECT count(*) AS total FROM app.wp006_probe"
expect_value wp006_app_reads_probe_table 1 from_backend myjcard_app "SELECT id FROM app.wp006_probe"
expect_error wp006_metrics_cannot_read_app_table "permission denied for schema app" \
  from_metrics_subnet myjcard_metrics "SELECT id FROM app.wp006_probe"
expect_error wp006_metrics_cannot_read_app_view "permission denied for schema app" \
  from_metrics_subnet myjcard_metrics "SELECT total FROM app.wp006_probe_stats"
expect_value wp006_metrics_holds_no_privilege_on_app_relations 0 \
  from_metrics_subnet myjcard_metrics "SELECT count(*) FROM pg_class
    WHERE relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'app') AND relkind IN ('r', 'v')
    AND has_table_privilege(oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')"
expect_error wp006_metrics_cannot_create_in_app "permission denied for schema app" \
  from_metrics_subnet myjcard_metrics "CREATE TABLE app.wp006_metrics (id int)"
expect_error wp006_metrics_cannot_create_in_public "permission denied for schema public" \
  from_metrics_subnet myjcard_metrics "CREATE TABLE public.wp006_metrics (id int)"
expect_error wp006_metrics_cannot_create_temp_table "permission denied to create temporary tables" \
  from_metrics_subnet myjcard_metrics "CREATE TEMP TABLE wp006_tmp (id int)"
expect_value wp006_metrics_is_member_of_no_role 0 from_metrics_subnet myjcard_metrics \
  "SELECT count(*) FROM pg_roles WHERE rolname <> current_user AND pg_has_role(current_user, oid, 'MEMBER')"
expect_value wp006_metrics_can_execute_pg_ls_waldir t from_metrics_subnet myjcard_metrics \
  "SELECT count(*) > 0 FROM pg_ls_waldir()"
expect_error wp006_app_cannot_execute_pg_ls_waldir "permission denied for function pg_ls_waldir" \
  from_backend myjcard_app "SELECT count(*) FROM pg_ls_waldir()"
expect_error wp006_metrics_cannot_execute_pg_ls_logdir "permission denied for function pg_ls_logdir" \
  from_metrics_subnet myjcard_metrics "SELECT count(*) FROM pg_ls_logdir()"
expect_value scr025_only_these_large_object_functions_are_open_to_any_role \
  "lo_close(integer),lo_get(oid),lo_get(oid,bigint,integer),lo_lseek(integer,integer,integer),lo_lseek64(integer,bigint,integer),lo_open(oid,integer),lo_tell(integer),lo_tell64(integer),lo_unlink(oid),loread(integer,integer)" \
  superuser_of_metrics_server "SELECT string_agg(DISTINCT p.oid::regprocedure::text COLLATE \"C\", ','
    ORDER BY p.oid::regprocedure::text COLLATE \"C\")
    FROM pg_proc AS p, pg_roles AS r WHERE p.prosrc LIKE 'be\\_lo%' AND NOT r.rolsuper
    AND has_function_privilege(r.oid, p.oid, 'EXECUTE')"
for role in myjcard_owner myjcard_app myjcard_ro myjcard_backup myjcard_metrics; do
  connect=from_backend
  [ "$role" != myjcard_metrics ] || connect=from_metrics_subnet
  for call in "${large_object_writes[@]}"; do
    expect_error "scr025_${role}_cannot_call_${call}" "permission denied for function ${call%%(*}" \
      "$connect" "$role" "SELECT $call"
  done
done
expect_value scr025_superuser_can_still_create_large_objects 1 \
  superuser_of_metrics_server "SELECT lo_unlink(lo_create(0))"
expect_value scr025_no_large_object_exists 0 \
  superuser_of_metrics_server "SELECT count(*) FROM pg_largeobject_metadata"
expect_ok wp006_metrics_cannot_see_sql_of_other_sessions metrics_role_cannot_see_sql_of_other_sessions
expect_value wp006_metrics_cannot_see_statement_text_of_other_roles "<insufficient privilege>" \
  from_metrics_subnet myjcard_metrics "SELECT DISTINCT query FROM pg_stat_statements
    WHERE userid <> (SELECT oid FROM pg_roles WHERE rolname = current_user)"
expect_ok wp006_metrics_connection_limit_is_five metrics_role_connection_limit_applies 5
expect_error wp006_metrics_statement_timeout_applies "canceling statement due to statement timeout" \
  from_metrics_subnet myjcard_metrics "SELECT pg_sleep(8)"
expect_value wp006_only_metrics_role_has_limits "myjcard_metrics:5:statement_timeout=5s,temp_file_limit=64MB" \
  superuser_of_metrics_server "SELECT string_agg(format('%s:%s:%s', rolname, rolconnlimit,
    array_to_string(rolconfig, ',')), ',') FROM pg_roles
    WHERE rolname LIKE 'myjcard%' AND (rolconnlimit <> -1 OR rolconfig IS NOT NULL)"

expect_value wp007_metrics_session_starts_with_temp_file_limit 64MB \
  from_metrics_subnet myjcard_metrics "SHOW temp_file_limit"
expect_error wp007_metrics_sort_above_limit_fails 'temporary file size exceeds "temp_file_limit"' \
  from_metrics_subnet myjcard_metrics "SET statement_timeout = 0; $(sort_of_megabytes 100)"
expect_value wp007_same_sort_completes_without_the_limit 100000 \
  superuser_of_metrics_server "$(sort_of_megabytes 100)"
expect_ok wp007_metrics_sort_below_limit_succeeds_on_disk metrics_sort_below_limit_spills_to_disk
while IFS='|' read -r case_name statement; do
  expect_error "wp007_metrics_cannot_${case_name}" 'permission denied to set parameter "temp_file_limit"' \
    from_metrics_subnet myjcard_metrics "$statement"
done <<'CASES'
raise_limit_in_session|SET temp_file_limit = '1GB'
remove_limit_in_session|SET temp_file_limit = -1
raise_limit_in_transaction|BEGIN; SET LOCAL temp_file_limit = '1GB'
raise_limit_with_set_config|SELECT set_config('temp_file_limit', '1GB', false)
reset_limit_in_session|RESET temp_file_limit
raise_limit_of_own_role|ALTER ROLE myjcard_metrics SET temp_file_limit = '1GB'
raise_limit_of_own_role_in_database|ALTER ROLE myjcard_metrics IN DATABASE myjcard SET temp_file_limit = '1GB'
reset_limit_of_own_role|ALTER ROLE myjcard_metrics RESET temp_file_limit
CASES
expect_error wp007_metrics_cannot_remove_limit_at_login 'permission denied to set parameter "temp_file_limit"' \
  metrics_login_with_unlimited_temp_files
expect_value wp007_metrics_reset_all_keeps_temp_file_limit "temp_file_limit=64MB" \
  from_metrics_subnet myjcard_metrics "BEGIN; ALTER ROLE myjcard_metrics RESET ALL;
    SELECT array_to_string(rolconfig, ',') FROM pg_roles WHERE rolname = current_user; ROLLBACK"

compose_rendered="$(compose_config)" || true
expect_ok ac4_compose_dev_config_is_valid compose_contains '"name": "myjcard-dev"'
expect_ok ac4_compose_mounts_named_volume_at_var_lib_postgresql \
  compose_contains '"type": "volume", "source": "pgdata", "target": "/var/lib/postgresql"'
expect_ok ac4_compose_healthcheck_uses_tcp_loopback \
  compose_contains "\"test\": [ \"CMD-SHELL\", \"$healthcheck\" ]"
expect_ok wp006_env_example_provides_metrics_password \
  compose_contains '"MYJCARD_METRICS_PASSWORD": "dev_metrics"'
expect_ok ac4_compose_publishes_only_on_loopback compose_contains '"host_ip": "127.0.0.1"'

expect_ok ac6_owner_can_create_table_in_app as_role myjcard_owner \
  "CREATE TABLE app.wp002_probe (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, label text NOT NULL)"
expect_value ac6_app_can_insert_select_update_delete_owner_table c as_role myjcard_app \
  "INSERT INTO app.wp002_probe (label) VALUES ('a'), ('b');
   UPDATE app.wp002_probe SET label = 'c' WHERE label = 'a';
   DELETE FROM app.wp002_probe WHERE label = 'b';
   SELECT label FROM app.wp002_probe"
expect_ok ac6_app_can_use_owner_sequence as_role myjcard_app \
  "SELECT nextval(pg_get_serial_sequence('app.wp002_probe', 'id'))"
expect_error ac6_app_cannot_create_table_in_app "permission denied for schema app" \
  as_role myjcard_app "CREATE TABLE app.wp002_app (id int)"
expect_error ac6_app_cannot_create_table_in_public "permission denied for schema public" \
  as_role myjcard_app "CREATE TABLE public.wp002_app (id int)"
expect_error ac6_app_cannot_alter_table "must be owner of table" \
  as_role myjcard_app "ALTER TABLE app.wp002_probe ADD COLUMN extra int"
expect_error ac6_app_cannot_create_index "must be owner of table" \
  as_role myjcard_app "CREATE INDEX wp002_probe_label_idx ON app.wp002_probe (label)"
expect_error ac6_app_cannot_drop_table "must be owner of table" \
  as_role myjcard_app "DROP TABLE app.wp002_probe"
expect_error ac6_app_cannot_truncate "permission denied for table wp002_probe" \
  as_role myjcard_app "TRUNCATE app.wp002_probe"
expect_error ac6_app_cannot_create_function_in_app "permission denied for schema app" \
  as_role myjcard_app "CREATE FUNCTION app.wp002_fn() RETURNS int LANGUAGE sql AS 'SELECT 1'"
expect_error ac6_app_cannot_create_schema "permission denied for database myjcard" \
  as_role myjcard_app "CREATE SCHEMA wp002_app"
expect_error ac6_app_cannot_create_temp_table "permission denied to create temporary tables" \
  as_role myjcard_app "CREATE TEMP TABLE wp002_tmp (id int)"
expect_error ac6_app_cannot_create_extension "permission denied" \
  as_role myjcard_app "CREATE EXTENSION hstore"

expect_error owner_cannot_create_in_public "permission denied for schema public" \
  as_role myjcard_owner "CREATE TABLE public.wp002_owner (id int)"
expect_error owner_cannot_create_role "permission denied to create role" \
  as_role myjcard_owner "CREATE ROLE wp002_role"
expect_error owner_cannot_create_extension "permission denied" \
  as_role myjcard_owner "CREATE EXTENSION hstore"

expect_error ro_cannot_read_owner_table_without_grant "permission denied for table wp002_probe" \
  as_role myjcard_ro "SELECT count(*) FROM app.wp002_probe"
expect_ok ro_owner_can_create_and_grant_view as_role myjcard_owner \
  "CREATE VIEW app.wp002_probe_stats AS SELECT count(*) AS total FROM app.wp002_probe;
   GRANT SELECT ON app.wp002_probe_stats TO myjcard_ro"
expect_value ro_can_select_granted_view 1 as_role myjcard_ro "SELECT total FROM app.wp002_probe_stats"
expect_error ro_cannot_write "permission denied for table wp002_probe" \
  as_role myjcard_ro "INSERT INTO app.wp002_probe (label) VALUES ('x')"
expect_error ro_cannot_create_in_app "permission denied for schema app" \
  as_role myjcard_ro "CREATE TABLE app.wp002_ro (id int)"

expect_value backup_can_pg_dump_custom_format 1 dump_as_backup
expect_error backup_cannot_write "permission denied for table wp002_probe" \
  as_role myjcard_backup "INSERT INTO app.wp002_probe (label) VALUES ('x')"
expect_error backup_cannot_create_in_app "permission denied for schema app" \
  as_role myjcard_backup "CREATE TABLE app.wp002_backup (id int)"

expect_ok secrets_absent_from_server_logs no_secret_in_logs
expect_ok secrets_slow_statement_bind_parameters_not_logged slow_bind_parameter_not_logged
expect_ok secrets_constraint_errors_do_not_log_bound_values constraint_errors_hide_values
expect_value secrets_log_settings_hide_values "terse,0,0" \
  as_superuser "SELECT concat_ws(',', current_setting('log_error_verbosity'),
    current_setting('log_parameter_max_length'), current_setting('log_parameter_max_length_on_error'))"
expect_value secrets_absent_from_pg_stat_statements 0 \
  as_superuser "SELECT count(*) FROM pg_stat_statements WHERE query ~* '(create|alter) +role'"

wait_ready "$server_upgrade"
expect_ok scr025_upgrade_precondition_volume_without_metrics_role downgrade_to_volume_without_metrics_role
expect_error scr025_upgrade_precondition_metrics_cannot_log_in "password authentication failed" \
  run_sql "$server_upgrade" "$socket" myjcard_metrics "$pw_myjcard_metrics" "SELECT 1"
expect_ok wp007_readme_suggests_dump_before_upgrade readme_suggests_dump_before_upgrade
expect_ok wp007_readme_dump_runs_as_written readme_dump first "$server_upgrade"
expect_value wp007_readme_dump_contains_existing_data 1 dump_lists_kept_table first
expect_value wp007_readme_dump_is_readable_only_by_its_owner 1 dump_permissions
expect_ok wp007_readme_checks_copy_before_update readme_checks_copy_before_update
expect_ok wp007_readme_check_accepts_a_complete_copy readme_check "$server_upgrade" first
expect_ok wp007_readme_check_refuses_incomplete_copies readme_check_refuses_incomplete_copies
expect_ok wp007_readme_reset_runs_for_an_intact_copy readme_reset_runs_for_an_intact_copy
expect_ok wp007_readme_reset_refuses_a_copy_with_one_changed_byte readme_reset_refuses_a_copy_with_one_changed_byte
expect_ok wp007_readme_reset_refuses_a_copy_without_checksum readme_reset_refuses_a_copy_without_checksum
first_dump="$(dump_checksum first)" || true
expect_error wp007_readme_dump_refuses_an_existing_file "cannot overwrite existing file" \
  readme_dump first "$server_upgrade"
expect_error wp007_readme_dump_with_database_down_fails "No such container" \
  readme_dump second "$run_id-absent"
expect_value wp007_readme_failed_dumps_keep_the_first_copy "$first_dump" dump_checksum first
expect_ok scr025_readme_upgrade_runs run_readme_upgrade
expect_value scr025_readme_upgrade_matches_a_new_volume "$fingerprint_before" \
  run_sql "$server_upgrade" "$socket" postgres "$pw_postgres" "$fingerprint_sql"
expect_value scr025_readme_upgrade_keeps_data 42 \
  run_sql "$client" "$server_upgrade" myjcard_app "$pw_myjcard_app" "SELECT id FROM app.wp006_keep"
expect_value scr025_readme_upgrade_adds_metrics_role myjcard_metrics \
  run_sql "$server_upgrade" "$socket" myjcard_metrics "$pw_myjcard_metrics" "SELECT current_user"
expect_ok scr025_readme_upgrade_applies_new_hba upgraded_server_rejects_metrics_role_over_tcp
expect_ok wp007_upgrade_precondition_metrics_role_without_temp_file_limit \
  run_sql "$server_upgrade" "$socket" postgres "$pw_postgres" "ALTER ROLE myjcard_metrics RESET temp_file_limit"
expect_ok scr025_readme_upgrade_can_run_twice run_readme_upgrade
expect_value wp007_readme_upgrade_limits_existing_metrics_role 64MB \
  run_sql "$server_upgrade" "$socket" myjcard_metrics "$pw_myjcard_metrics" "SHOW temp_file_limit"

expect_ok wp007_restore_precondition_data_changed run_sql "$client" "$server_upgrade" myjcard_app "$pw_myjcard_app" \
  "UPDATE app.wp006_keep SET id = 7"
expect_value wp007_readme_failed_restore_changes_nothing 7 failed_restore_changes_nothing
expect_ok wp007_readme_restore_runs_as_written readme_restore "$server_upgrade" first
expect_value wp007_readme_restore_recovers_data 42 \
  run_sql "$client" "$server_upgrade" myjcard_app "$pw_myjcard_app" "SELECT id FROM app.wp006_keep"
expect_value wp007_readme_restore_keeps_roles_and_privileges "$fingerprint_before" \
  run_sql "$server_upgrade" "$socket" postgres "$pw_postgres" "$fingerprint_sql"
expect_ok wp007_readme_restore_into_a_new_volume readme_restore "$server_hold" first
expect_value wp007_readme_restore_into_a_new_volume_recovers_data 42 \
  run_sql "$server_hold" "$socket" myjcard_app x "SELECT id FROM app.wp006_keep"
expect_value wp007_readme_restore_into_a_new_volume_keeps_privileges "$fingerprint_before" \
  run_sql "$server_hold" "$socket" postgres x "$fingerprint_sql"

expect_ok ac2_initialised_volume_restarts_and_serves restart_serves

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
