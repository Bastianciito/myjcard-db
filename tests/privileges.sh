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
secrets_dir="$(mktemp -d)"
compose_dir="$(mktemp -d)"
hold_dir="$(mktemp -d)"
data_dir=/var/lib/postgresql/18/docker
marker="$data_dir/myjcard-initdb-complete"
healthcheck_args=(pg_isready -h 127.0.0.1 -U myjcard_app -d myjcard)
healthcheck="${healthcheck_args[*]}"
socket=/var/run/postgresql
passed=0
failed=0

cleanup() {
  docker rm -fv "$server" "$server_files" "$server_missing" "$server_open" "$server_both" \
    "$server_admin" "$server_cidr_all" "$server_cidr_inject" "$server_cidr_bad_ip" \
    "$server_samehost" "$server_ipv6" "$server_cidr_leading_zero" "$server_ipv6_colon" \
    "$server_ipv6_nine_groups" "$server_hold" "$half_seed" "$server_half" \
    "$client" >/dev/null 2>&1 || true
  docker volume rm "$half_volume" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$secrets_dir" "$compose_dir" "$hold_dir"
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
roles="postgres myjcard_owner myjcard_app myjcard_ro myjcard_backup"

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

no_secret_in_logs() {
  local logs role
  logs="$(docker logs "$server" 2>&1; docker logs "$server_files" 2>&1)"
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
    -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x "$@" "$image" >/dev/null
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
  docker run -d --name "$server" --network "$network" \
  -e POSTGRES_PASSWORD -e MYJCARD_OWNER_PASSWORD -e MYJCARD_APP_PASSWORD \
  -e MYJCARD_RO_PASSWORD -e MYJCARD_BACKUP_PASSWORD "$image" >/dev/null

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
  -e PG_ALLOWED_CIDR=192.0.2.0/24 "$image" >/dev/null
docker cp -q "$secrets_dir/." "$server_files:/tmp/secrets"
docker start "$server_files" >/dev/null

docker run -d --name "$server_missing" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_BACKUP_PASSWORD=x "$image" >/dev/null

start_with_dummy_passwords "$server_open" -e PG_ALLOWED_CIDR=0.0.0.0/0
start_with_dummy_passwords "$server_admin" -e POSTGRES_USER=admin
start_with_dummy_passwords "$server_cidr_all" -e PG_ALLOWED_CIDR=all
start_with_dummy_passwords "$server_cidr_inject" -e "PG_ALLOWED_CIDR=10.0.0.0/8 trust"
start_with_dummy_passwords "$server_cidr_bad_ip" -e PG_ALLOWED_CIDR=999.0.0.0/8
start_with_dummy_passwords "$server_samehost" -e PG_ALLOWED_CIDR=samehost
start_with_dummy_passwords "$server_ipv6" -e PG_ALLOWED_CIDR=fd00:db8::/64
start_with_dummy_passwords "$server_cidr_leading_zero" -e PG_ALLOWED_CIDR=010.0.0.0/8
start_with_dummy_passwords "$server_ipv6_colon" -e PG_ALLOWED_CIDR=:/1
start_with_dummy_passwords "$server_ipv6_nine_groups" -e PG_ALLOWED_CIDR=1:2:3:4:5:6:7:8:9/64

printf '%s\n' '#!/usr/bin/env bash' 'until [ -e /tmp/myjcard-release-init ]; do sleep 0.1; done' \
  >"$hold_dir/03z-hold.sh"
chmod 0755 "$hold_dir" "$hold_dir/03z-hold.sh"
docker create --name "$server_hold" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x "$image" >/dev/null
docker cp -q "$hold_dir/03z-hold.sh" "$server_hold:/docker-entrypoint-initdb.d/03z-hold.sh"
docker start "$server_hold" >/dev/null

docker volume create "$half_volume" >/dev/null
docker run -d --name "$half_seed" --network "$network" -v "$half_volume:/var/lib/postgresql" \
  --entrypoint docker-entrypoint.sh \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e PG_ALLOWED_CIDR=0.0.0.0/0 \
  "$image" postgres -c config_file=/etc/postgresql/postgresql.conf >/dev/null

docker run -d --name "$server_both" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_OWNER_PASSWORD_FILE=/etc/hostname \
  -e MYJCARD_APP_PASSWORD=x -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x "$image" >/dev/null

wait_ready "$server"
wait_ready "$server_files"
expect_ok ac4_healthcheck_fails_while_initdb_runs healthcheck_fails_during_initdb
expect_ok ac4_healthcheck_passes_after_initdb healthcheck_passes_after_initdb
expect_ok ac4_healthcheck_leaves_no_rejection_in_log healthcheck_leaves_no_rejection_in_log
wait_ready "$server_samehost"
wait_ready "$server_ipv6"

expect_ok ac1_dockerfile_from_official_postgres_18_by_digest from_is_pinned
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
  "myjcard_app:100000,myjcard_backup:100000,myjcard_owner:100000,myjcard_ro:100000" \
  as_superuser "SELECT string_agg(format('%s:%s%s%s%s%s%s', rolname, rolcanlogin::int,
    rolsuper::int, rolcreatedb::int, rolcreaterole::int, rolreplication::int, rolbypassrls::int),
    ',' ORDER BY rolname) FROM pg_roles WHERE rolname LIKE 'myjcard%'"
expect_value ac2_passwords_stored_as_scram 5 \
  as_superuser "SELECT count(*) FROM pg_authid WHERE rolname IN ('postgres', 'myjcard_owner',
    'myjcard_app', 'myjcard_ro', 'myjcard_backup') AND rolpassword LIKE 'SCRAM-SHA-256\$%'"
expect_value ac2_only_backup_is_member_of_pg_read_all_data "myjcard_backup>pg_read_all_data" \
  as_superuser "SELECT string_agg(format('%s>%s', member::regrole, roleid::regrole), ',')
    FROM pg_auth_members WHERE member::regrole::text LIKE 'myjcard%'"
expect_value ac2_database_myjcard_exists_owned_by_postgres postgres \
  as_superuser "SELECT datdba::regrole FROM pg_database WHERE datname = 'myjcard'"
expect_value ac2_database_myjcard_acl_is_exact \
  "myjcard_app=c/postgres,myjcard_backup=c/postgres,myjcard_owner=c/postgres,myjcard_ro=c/postgres,postgres=CTc/postgres" \
  as_superuser "SELECT array_to_string(ARRAY(SELECT item::text FROM unnest(datacl) AS acl (item)
    ORDER BY 1), ',') FROM pg_database WHERE datname = 'myjcard'"
expect_ok ac2_initdb_writes_completion_marker marker_written
expect_value ac2_only_myjcard_roles_can_connect "t,t,t,t,f,f" \
  as_superuser "SELECT concat_ws(',', has_database_privilege('myjcard_owner', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_app', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_ro', 'myjcard', 'CONNECT'),
    has_database_privilege('myjcard_backup', 'myjcard', 'CONNECT'),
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
expect_value ac2_schema_app_usage_for_app_and_ro_only "t,t,f,f" \
  as_superuser "SELECT concat_ws(',', has_schema_privilege('myjcard_app', 'app', 'USAGE'),
    has_schema_privilege('myjcard_ro', 'app', 'USAGE'),
    has_schema_privilege('myjcard_backup', 'app', 'CREATE'),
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
  "local all postgres  scram-sha-256|local myjcard all  scram-sha-256|host all postgres all reject|host myjcard all samenet scram-sha-256" \
  as_superuser "SELECT string_agg(format('%s %s %s %s %s', type, array_to_string(database, ','),
    array_to_string(user_name, ','), coalesce(address, ''), auth_method), '|' ORDER BY rule_number)
    FROM pg_hba_file_rules"
expect_value ac3_pg_hba_uses_pg_allowed_cidr "host myjcard all 192.0.2.0 255.255.255.0 scram-sha-256" \
  run_sql "$server_files" "$socket" postgres "$pw_postgres" "SELECT format('%s %s %s %s %s %s',
    type, array_to_string(database, ','), array_to_string(user_name, ','), address, netmask,
    auth_method) FROM pg_hba_file_rules WHERE auth_method = 'scram-sha-256' AND type = 'host'"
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
expect_value ac3_samehost_cidr_accepted "host all postgres all  reject|host myjcard all samehost  scram-sha-256" \
  host_rules_of "$server_samehost"
expect_error ac3_samehost_rejects_other_containers "no pg_hba.conf entry" \
  run_sql "$client" "$server_samehost" myjcard_app x "SELECT 1"
expect_value ac3_ipv6_cidr_accepted \
  "host all postgres all  reject|host myjcard all fd00:db8:: ffff:ffff:ffff:ffff:: scram-sha-256" \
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

compose_rendered="$(compose_config)" || true
expect_ok ac4_compose_dev_config_is_valid compose_contains '"name": "myjcard-dev"'
expect_ok ac4_compose_mounts_named_volume_at_var_lib_postgresql \
  compose_contains '"type": "volume", "source": "pgdata", "target": "/var/lib/postgresql"'
expect_ok ac4_compose_healthcheck_uses_tcp_loopback \
  compose_contains "\"test\": [ \"CMD-SHELL\", \"$healthcheck\" ]"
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

expect_ok ac2_initialised_volume_restarts_and_serves restart_serves

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
