set shell := ["bash", "-euo", "pipefail", "-c"]

default:
    @just --list

hooks:
    @command -v pre-commit >/dev/null || { echo "missing required tool: pre-commit" >&2; exit 1; }
    pre-commit install --install-hooks --hook-type pre-commit --hook-type commit-msg

check:
    @command -v pre-commit >/dev/null || { echo "missing required tool: pre-commit" >&2; exit 1; }
    pre-commit run --all-files
