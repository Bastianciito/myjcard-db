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
| `scripts/local-data.sh` | Behind `just backup`, `just restore` and `just reset` |
| `tests/local-data.sh` | Test of those recipes on a throwaway Compose project |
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

Each password comes from exactly one of the two variables. `entrypoint.sh` checks every variable before initdb runs, so a missing password, both variables set, a bad `PG_ALLOWED_CIDR` or `PG_METRICS_CIDR`, or another superuser name stops the container before any data exists. The last initdb script leaves `myjcard-initdb-complete` in the data directory; a data directory without it is never started, so an interrupted initialisation leaves the database down, not open. Every connection, socket included, authenticates with `scram-sha-256`. Logs are terse and never carry bind parameter values or row content. The initdb scripts run only when the volume is empty, so changing them, `PG_ALLOWED_CIDR` or `PG_METRICS_CIDR` needs `just reset delete-local-data` locally, or the steps of [Updating an existing local database](#updating-an-existing-local-database); volumes created before the completion marker existed need `just reset delete-local-data`.

`myjcard_app` is also admitted from loopback, whatever `PG_ALLOWED_CIDR` says, so the healthcheck works inside the container. `myjcard_metrics` is refused from every address outside `PG_METRICS_CIDR`, even those `PG_ALLOWED_CIDR` admits. `samenet` covers every network the container is attached to, so the image refuses to initialise with it, or with `samehost`, once `PG_METRICS_CIDR` is set.

`just up` creates `.env` only when it is missing. An older `.env` needs the line `MYJCARD_METRICS_PASSWORD=dev_metrics` before `just reset delete-local-data`; without it the new volume is not initialised.

## Copying and restoring the local data

| Command | Does |
|---------|------|
| `just backup` | Saves a copy, proves that it can be restored by restoring it into a temporary database, saves its checksum and prints its name. If any step fails, it saves no copy |
| `just verify <copy>` | Fails if the copy is not exactly the one that `just backup` checked |
| `just restore <copy>` | Verifies the copy and replaces the contents of the database with the copy, so later changes are lost. It refuses to start while the API or any other client is connected. If it fails, it says whether anything changed |
| `just reset` | Saves a new copy as `just backup` does, prints its name, and only then deletes the local data and starts an empty database. If the copy fails, a client is connected or the database is not running, it deletes nothing |
| `just reset delete-local-data` | Deletes the local data **without a copy** |

Copies are named `myjcard-<UTC date and time>.dump`, stay in this folder, and only your user can read them. Git ignores them. Never edit or delete the `.sha256` file next to a copy: without it, the copy is refused.

To go back to a copy, stop the API and run:

```sh
just restore myjcard-YYYYMMDDTHHMMSSZ.dump
```

If it fails because `other objects depend on` something, those objects were created after the copy. Start from an empty database instead; `just reset` saves the current data first:

```sh
just reset
just restore myjcard-YYYYMMDDTHHMMSSZ.dump
```

If the database does not start, no new copy can be made. This checks an earlier copy, deletes the local data and restores the copy:

```sh
copy=myjcard-YYYYMMDDTHHMMSSZ.dump
just verify "$copy" && just reset delete-local-data && just restore "$copy"
```

If one of these commands is killed by force (`kill -9`, a crash of the computer), or says that something may be unfinished or was not deleted:

- **`just backup` or `just reset`** can leave a `myjcard-*.dump.partial` file, which holds your data. Delete it with `rm myjcard-*.dump.partial`. The next backup removes the temporary database.
- **`just restore`** can still finish inside the server without telling you. Run `docker compose -f compose.dev.yaml restart` to end it, and then check the data: it is either as before or the copy, never a mix.
- **`just reset`** blocks new connections just before it deletes. Once the deletion starts, Ctrl-C no longer stops it; run `just up` afterwards. After a forced kill, or if the volume could not be deleted, the block can stay behind: run `just up`. If the database is empty, the deletion had finished: restore the new copy. If you get `not currently accepting connections`, nothing was deleted, and this allows connections again:

```sh
docker compose -f compose.dev.yaml exec -T postgres bash -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -X -w -h /var/run/postgresql -U postgres -c "ALTER DATABASE myjcard ALLOW_CONNECTIONS true"'
```

## Updating an existing local database

To apply the current roles, privileges and `pg_hba.conf` to a database that already has data, and keep it:

1. Save a copy while the previous container is still running, and continue only if it prints the name of the copy:

```sh
just backup
```

   It works with a container of an earlier image. If that container is stopped, start it first with `docker compose -f compose.dev.yaml up -d --wait --no-build --no-recreate`, not with `just up`, which replaces it. If it no longer exists, for example after `just down`, do steps 2 and 3, then run `just backup` before step 4.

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

## Development

Requirements: `git`, `jq`, [`just`](https://just.systems), [`pre-commit`](https://pre-commit.com) and Docker with Compose v2.

| Recipe | Does |
|--------|------|
| `just up` | `docker compose -f compose.dev.yaml up -d --wait --build`: rebuilds the image and waits until the healthcheck (`pg_isready` as `myjcard_app` over TCP on `127.0.0.1`) passes; creates `.env` from `.env.example` if missing |
| `just down` | Stops it, keeping the data |
| `just backup`, `just verify <copy>`, `just restore <copy>`, `just reset` | See [Copying and restoring the local data](#copying-and-restoring-the-local-data) |
| `just psql [role]` | `psql` inside the container, as `myjcard_app` by default |
| `just logs` | Follows the database logs |
| `just check` | `gitleaks`, `sqlfluff` and the comment and private file checks of `myjcard-ci` through `pre-commit`, `tests/release.sh`, image build, `tests/privileges.sh` and `tests/local-data.sh` |
| `just test` | Image build, `tests/privileges.sh` and `tests/local-data.sh` only |
| `just hooks` | Installs the `pre-commit` and `commit-msg` git hooks |

`tests/privileges.sh` and `tests/local-data.sh` start their own containers, never read `.env`, and remove everything they created.

## Releases

`release-please` keeps a release pull request open; merging it publishes the signed image `ghcr.io/bastianciito/myjcard-db` with that version. Commits of type `feat`, `fix`, `deps`, `perf`, `revert`, `build` and `refactor` cause a release, so a change to `image/` must use one of them. A weekly run scans the published image.

## Contributing

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org). Secrets never enter the repository: `.env` is ignored and `gitleaks` scans every commit.

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE).
