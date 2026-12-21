# myjcard-db

PostgreSQL image of myjcard, a personal spaced-repetition web app: server configuration, roles, extensions and the local development database. Tables are not defined here: the API's Alembic migrations own every object of schema `app`.

## Layout

| Path | Purpose |
|------|---------|
| `image/Dockerfile` | Official `postgres:18` image pinned by digest, running as `postgres` |
| `image/postgresql.conf` | Server configuration |
| `image/initdb/` | First-start scripts: `pg_hba.conf`, roles, database privileges, extensions |
| `compose.dev.yaml` | Local database on `127.0.0.1:5432` |
| `.env.example` | Development-only credentials |
| `tests/privileges.sh` | Role, privilege and authentication test against throwaway containers |

## Roles

| Role | Can |
|------|-----|
| `postgres` | Superuser, used only by initdb; refused over TCP |
| `myjcard_owner` | Owns schema `app`, runs DDL (Alembic) |
| `myjcard_app` | `SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables of `myjcard_owner` in `app`, no DDL |
| `myjcard_ro` | `USAGE` on `app`; `SELECT` only on views granted by their migration |
| `myjcard_backup` | Member of `pg_read_all_data`, for `pg_dump` |

Besides the superuser, only these four roles may connect to database `myjcard`. Extensions `ltree`, `pg_trgm`, `citext` and `pg_stat_statements` live in schema `public`, where only the superuser may create objects.

## Configuration

| Variable | Meaning |
|----------|---------|
| `POSTGRES_PASSWORD` or `POSTGRES_PASSWORD_FILE` | Superuser password |
| `MYJCARD_OWNER_PASSWORD` or `MYJCARD_OWNER_PASSWORD_FILE` | `myjcard_owner` password |
| `MYJCARD_APP_PASSWORD` or `MYJCARD_APP_PASSWORD_FILE` | `myjcard_app` password |
| `MYJCARD_RO_PASSWORD` or `MYJCARD_RO_PASSWORD_FILE` | `myjcard_ro` password |
| `MYJCARD_BACKUP_PASSWORD` or `MYJCARD_BACKUP_PASSWORD_FILE` | `myjcard_backup` password |
| `PG_ALLOWED_CIDR` | Clients allowed over TCP: `samenet` (default), `samehost` or one CIDR; `/0` is refused |

Each password comes from exactly one of the two variables; initialisation aborts when one is missing or both are set. Every connection, socket included, authenticates with `scram-sha-256`. The initdb scripts run only when the volume is empty, so changing them or `PG_ALLOWED_CIDR` needs `just reset` locally.

## Development

Requirements: `git`, [`just`](https://just.systems), [`pre-commit`](https://pre-commit.com) and Docker with Compose v2.

| Recipe | Does |
|--------|------|
| `just up` | Builds the image and starts the database, creating `.env` from `.env.example` if missing |
| `just down` | Stops it, keeping the data |
| `just reset` | Deletes the volume and starts again from scratch |
| `just psql [role]` | `psql` inside the container, as `myjcard_app` by default |
| `just logs` | Follows the database logs |
| `just check` | `gitleaks` and `sqlfluff` through `pre-commit`, image build and `tests/privileges.sh` |
| `just test` | Image build and `tests/privileges.sh` only |
| `just hooks` | Installs the `pre-commit` and `commit-msg` git hooks |

`tests/privileges.sh` starts its own containers and network with random passwords, never reads `.env`, and removes everything it created.

## Contributing

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org). Secrets never enter the repository: `.env` is ignored and `gitleaks` scans every commit.

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE).
