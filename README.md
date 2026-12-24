# myjcard-db

PostgreSQL image of myjcard, a personal spaced-repetition web app: server configuration, roles, extensions and the local development database. Tables are not defined here: the API's Alembic migrations own every object of schema `app`.

## Layout

| Path | Purpose |
|------|---------|
| `image/Dockerfile` | Official `postgres:18` image pinned by digest, running as `postgres` and without `gosu`: it refuses to start the server as root |
| `image/entrypoint.sh` | Wraps the official entrypoint: validates every input before initdb and refuses a half-initialised data directory |
| `image/lib/inputs.sh` | Input validation shared by the entrypoint and the initdb scripts |
| `image/postgresql.conf` | Server configuration |
| `image/initdb/` | First-start scripts: `pg_hba.conf`, roles, database privileges, extensions, then the completion marker |
| `compose.dev.yaml` | Local database on `127.0.0.1:5432` |
| `.env.example` | Development-only credentials |
| `tests/privileges.sh` | Role, privilege and authentication test against throwaway containers; also the image check of the workflows |
| `tests/release.sh` | Test of the first version and of the commit types that release |
| `.github/workflows/` | Callers of the shared workflows of [`myjcard-ci`](https://github.com/Bastianciito/myjcard-ci) |

## Roles

| Role | Can |
|------|-----|
| `postgres` | Superuser, used only by initdb; local socket only, refused over TCP |
| `myjcard_owner` | Owns schema `app`, runs DDL (Alembic) |
| `myjcard_app` | `SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables of `myjcard_owner` in `app`, no DDL |
| `myjcard_ro` | `USAGE` on `app`; `SELECT` only on views granted by their migration |
| `myjcard_backup` | Member of `pg_read_all_data`, for `pg_dump` |
| `myjcard_metrics` | `EXECUTE` on `pg_ls_waldir()` for the Postgres exporter; no access to `app`, no `pg_monitor`; at most 5 connections, `statement_timeout` of 5 s, `temp_file_limit` of 64 MB per process. Only the superuser can change `temp_file_limit`; the role can change its own `statement_timeout`. These limits do not fully protect the disk from someone who has its password |

Besides the superuser, only these five roles may connect, and only to database `myjcard`: `pg_hba.conf` admits no other database for them. Extensions `ltree`, `pg_trgm`, `citext` and `pg_stat_statements` live in schema `public`, where only the superuser may create objects. No other role can create temporary tables, or create or write large objects.

## Configuration

| Variable | Meaning |
|----------|---------|
| `POSTGRES_PASSWORD` or `POSTGRES_PASSWORD_FILE` | Superuser password |
| `MYJCARD_OWNER_PASSWORD` or `MYJCARD_OWNER_PASSWORD_FILE` | `myjcard_owner` password |
| `MYJCARD_APP_PASSWORD` or `MYJCARD_APP_PASSWORD_FILE` | `myjcard_app` password |
| `MYJCARD_RO_PASSWORD` or `MYJCARD_RO_PASSWORD_FILE` | `myjcard_ro` password |
| `MYJCARD_BACKUP_PASSWORD` or `MYJCARD_BACKUP_PASSWORD_FILE` | `myjcard_backup` password |
| `MYJCARD_METRICS_PASSWORD` or `MYJCARD_METRICS_PASSWORD_FILE` | `myjcard_metrics` password |
| `PG_ALLOWED_CIDR` | Clients allowed over TCP, for every role except `postgres` and `myjcard_metrics`: `samenet` (default), `samehost` or one valid IPv4 or IPv6 CIDR; anything else, or a `/0` prefix, aborts initialisation. Must be a CIDR when `PG_METRICS_CIDR` is set |
| `PG_METRICS_CIDR` | Optional: the only TCP origin of `myjcard_metrics`, one valid IPv4 or IPv6 CIDR (no keywords, no `/0` prefix) that does not overlap `PG_ALLOWED_CIDR`; anything else aborts initialisation. Unset or empty, that role cannot log in over TCP |
| `POSTGRES_USER` | Must stay `postgres` (the default); any other value aborts initialisation |

Each password comes from exactly one of the two variables. `entrypoint.sh` checks every variable before initdb runs, so a missing password, both variables set, a bad `PG_ALLOWED_CIDR` or `PG_METRICS_CIDR`, or another superuser name stops the container before any data exists. The last initdb script leaves `myjcard-initdb-complete` in the data directory; a data directory without it is never started, so an interrupted initialisation leaves the database down, not open. Every connection, socket included, authenticates with `scram-sha-256`. Logs are terse and never carry bind parameter values or row content. The initdb scripts run only when the volume is empty, so changing them, `PG_ALLOWED_CIDR` or `PG_METRICS_CIDR` needs `just reset` locally, or the steps of [Updating an existing local database](#updating-an-existing-local-database); volumes created before the completion marker existed need `just reset`.

`myjcard_app` is also admitted from loopback, whatever `PG_ALLOWED_CIDR` says, so the healthcheck works inside the container. `myjcard_metrics` is refused from every address outside `PG_METRICS_CIDR`, even those `PG_ALLOWED_CIDR` admits. `samenet` covers every network the container is attached to, so the image refuses to initialise with it, or with `samehost`, once `PG_METRICS_CIDR` is set.

`just up` creates `.env` only when it is missing. An older `.env` needs the line `MYJCARD_METRICS_PASSWORD=dev_metrics` before `just reset`; without it the new volume is not initialised.

## Updating an existing local database

`just reset` deletes the local data. To apply the current roles, privileges and `pg_hba.conf` to a database that already has data, and keep it:

1. While the database is still running, save a copy of its data. Each copy gets a new name with the UTC date and time, never replaces another file, and only your user can read it. Git ignores `*.dump`. Continue only if the command succeeds; if it fails, delete the incomplete file it left:

```sh
(
umask 077
set -o noclobber
docker compose -f compose.dev.yaml exec -T postgres bash -euo pipefail <<'DUMP' >"myjcard-$(date -u +%Y%m%dT%H%M%SZ).dump"
PGPASSWORD="$MYJCARD_BACKUP_PASSWORD" pg_dump -w -Fc -h /var/run/postgresql -U myjcard_backup -d myjcard
DUMP
)
```

   Then check the copy and save its checksum, with the name of your copy in the three places. Continue only if it ends without an error. The checksum is saved once: never delete or replace it, because it shows whether the copy changed later:

```sh
(
set -o noclobber
docker compose -f compose.dev.yaml exec -T postgres pg_restore -f /dev/null <myjcard-YYYYMMDDTHHMMSSZ.dump &&
  shasum -a 256 myjcard-YYYYMMDDTHHMMSSZ.dump >myjcard-YYYYMMDDTHHMMSSZ.dump.sha256
)
```

2. Add the line `MYJCARD_METRICS_PASSWORD=dev_metrics` to `.env` if it is missing.
3. Run `just up`, which recreates the container with the current image and keeps the volume.
4. Run the initdb scripts again; they are idempotent and touch no table. Sessions already open keep their old limits until they reconnect:

```sh
docker compose -f compose.dev.yaml exec -T postgres bash -euo pipefail <<'UPGRADE'
export PGPASSWORD="$POSTGRES_PASSWORD"
cd /docker-entrypoint-initdb.d
./01-roles.sh
psql -X -q -w -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d myjcard -f 02-database.sql
./00-hba.sh
psql -X -q -w -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d myjcard -c 'SELECT pg_reload_conf()'
UPGRADE
```

### Restoring the copy

Stop the API first, and put the name of your copy in the command. It replaces the current contents of the database with the copy, so later changes are lost. If it fails, nothing changes:

```sh
docker compose -f compose.dev.yaml exec -T postgres bash -euo pipefail -c '
PGPASSWORD="$POSTGRES_PASSWORD" pg_restore -w --clean --if-exists --single-transaction -h /var/run/postgresql -U postgres -d myjcard
' <myjcard-YYYYMMDDTHHMMSSZ.dump
```

Only two cases need a reset, which **deletes the local data**: the database does not start, or the restore fails with `cannot drop ... because other objects depend on it`, which means that objects were created after the copy. If the restore fails with any other error, do not reset: the copy may be damaged and the database may be the only good one left.

This command resets only if the copy is still the one checked in step 1. If it reports an error, or the copy has no saved checksum, do not run `just reset` on its own:

```sh
shasum -a 256 -c myjcard-YYYYMMDDTHHMMSSZ.dump.sha256 && just reset
```

Then run the restore command again.

## Development

Requirements: `git`, `jq`, [`just`](https://just.systems), [`pre-commit`](https://pre-commit.com) and Docker with Compose v2.

| Recipe | Does |
|--------|------|
| `just up` | `docker compose -f compose.dev.yaml up -d --wait --build`: rebuilds the image and waits until the healthcheck (`pg_isready` as `myjcard_app` over TCP on `127.0.0.1`) passes; creates `.env` from `.env.example` if missing |
| `just down` | Stops it, keeping the data |
| `just reset` | Deletes the volume and starts again from scratch |
| `just psql [role]` | `psql` inside the container, as `myjcard_app` by default |
| `just logs` | Follows the database logs |
| `just check` | `gitleaks`, `sqlfluff` and the comment and private file checks of `myjcard-ci` through `pre-commit`, `tests/release.sh`, image build and `tests/privileges.sh` |
| `just test` | Image build and `tests/privileges.sh` only |
| `just hooks` | Installs the `pre-commit` and `commit-msg` git hooks |

`tests/privileges.sh` starts its own containers and network with random passwords, never reads `.env`, and removes everything it created.

## Releases

`release-please` keeps a release pull request open; merging it publishes the signed image `ghcr.io/bastianciito/myjcard-db` with that version. Commits of type `feat`, `fix`, `deps`, `perf`, `revert`, `build` and `refactor` cause a release, so a change to `image/` must use one of them. A weekly run scans the published image.

## Contributing

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org). Secrets never enter the repository: `.env` is ignored and `gitleaks` scans every commit.

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE).
