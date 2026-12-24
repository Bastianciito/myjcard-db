#!/usr/bin/env bash
set -euo pipefail

source /usr/local/lib/myjcard/inputs.sh

starts_server() {
  [[ "${1:-}" == postgres || "${1:-}" == -* ]]
}

if starts_server "$@"; then
  if ((EUID == 0)); then
    input_error "run this image as the postgres user, not as root" || exit 1
  fi
  if [[ -s "$PGDATA/PG_VERSION" ]]; then
    if [[ ! -f "$initdb_marker" ]]; then
      input_error "data directory ${PGDATA} is not fully initialised; remove the volume and start again" ||
        exit 1
    fi
  else
    validate_inputs || exit 1
  fi
fi

exec docker-entrypoint.sh "$@"
