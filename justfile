set shell := ["bash", "-euo", "pipefail", "-c"]

compose := "docker compose -f compose.dev.yaml"
test_image := "myjcard-db:test"

default:
    @just --list

hooks: (_require "pre-commit")
    pre-commit install --install-hooks --hook-type pre-commit --hook-type commit-msg

check: lint release-config test

lint: (_require "pre-commit")
    pre-commit run --all-files

release-config: (_require "jq")
    tests/release.sh

build: (_require "docker")
    docker build --tag {{ test_image }} image

test: build
    tests/privileges.sh {{ test_image }}
    tests/local-data.sh {{ test_image }}

up: _env (_require "docker")
    {{ compose }} up -d --wait --build

down: (_require "docker")
    {{ compose }} down

backup: (_require "docker")
    @scripts/local-data.sh backup

verify $copy:
    @scripts/local-data.sh verify "$copy"

restore $copy: (_require "docker")
    @scripts/local-data.sh restore "$copy"

reset confirmation="": (_before_reset confirmation) _wipe up

psql $role="myjcard_app": (_require "docker")
    @[[ "$role" =~ ^(postgres|myjcard_(owner|app|ro|backup|metrics))$ ]] || { echo "unknown role: $role" >&2; exit 1; }
    @{{ compose }} exec postgres bash -c 'var="${1^^}_PASSWORD"; PGPASSWORD="${!var}" exec psql -h /var/run/postgresql -U "$1" -d myjcard' _ "$role"

logs: (_require "docker")
    {{ compose }} logs --follow postgres

_before_reset $confirmation: (_require "docker")
    @scripts/local-data.sh before-reset "$confirmation"

_wipe: (_require "docker")
    {{ compose }} down --volumes

_env:
    @[ -f .env ] || { cp .env.example .env; echo "created .env from .env.example"; }

_require +tools:
    @for tool in {{ tools }}; do command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }; done
