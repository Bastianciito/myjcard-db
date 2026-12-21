set shell := ["bash", "-euo", "pipefail", "-c"]

default:
    @just --list

hooks: (_require "pre-commit")
    pre-commit install --install-hooks --hook-type pre-commit --hook-type commit-msg

check: (_require "pre-commit")
    pre-commit run --all-files

_require +tools:
    @for tool in {{ tools }}; do command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }; done
