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
client="$run_id-client"
secrets_dir="$(mktemp -d)"
socket=/var/run/postgresql
passed=0
failed=0

cleanup() {
  docker rm -fv "$server" "$server_files" "$server_missing" "$server_open" "$server_both" "$client" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$secrets_dir"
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
  local container="$1" host="$2" role="$3" password="$4" sql="$5"
  PGPASSWORD="$password" docker exec -i -e PGPASSWORD "$container" \
    psql -X -q -w -v ON_ERROR_STOP=1 -tA -h "$host" -U "$role" -d myjcard <<<"$sql" 2>&1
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

docker run -d --name "$server_open" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_APP_PASSWORD=x \
  -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x -e PG_ALLOWED_CIDR=0.0.0.0/0 "$image" >/dev/null

docker run -d --name "$server_both" --network "$network" \
  -e POSTGRES_PASSWORD=x -e MYJCARD_OWNER_PASSWORD=x -e MYJCARD_OWNER_PASSWORD_FILE=/etc/hostname \
  -e MYJCARD_APP_PASSWORD=x -e MYJCARD_RO_PASSWORD=x -e MYJCARD_BACKUP_PASSWORD=x "$image" >/dev/null

wait_ready "$server"
wait_ready "$server_files"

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
expect_ok ac2_missing_password_aborts_init init_aborts "$server_missing" MYJCARD_RO_PASSWORD
expect_ok ac2_password_and_file_together_abort_init init_aborts "$server_both" "mutually exclusive"

expect_value ac3_pg_hba_scram_only_with_default_samenet \
  "local all all  scram-sha-256|host all postgres all reject|host all all samenet scram-sha-256" \
  as_superuser "SELECT string_agg(format('%s %s %s %s %s', type, array_to_string(database, ','),
    array_to_string(user_name, ','), coalesce(address, ''), auth_method), '|' ORDER BY rule_number)
    FROM pg_hba_file_rules"
expect_value ac3_pg_hba_uses_pg_allowed_cidr "host all all 192.0.2.0 255.255.255.0 scram-sha-256" \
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
expect_ok ac3_open_cidr_aborts_init init_aborts "$server_open" PG_ALLOWED_CIDR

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
expect_value secrets_absent_from_pg_stat_statements 0 \
  as_superuser "SELECT count(*) FROM pg_stat_statements WHERE query ~* '(create|alter) +role'"

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
