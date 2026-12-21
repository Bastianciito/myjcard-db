#!/usr/bin/env bash
set -euo pipefail

source /usr/local/lib/myjcard/inputs.sh

require_postgres_superuser
allowed="$(allowed_cidr)"

printf '%s\n' \
  'local all postgres scram-sha-256' \
  'local myjcard all scram-sha-256' \
  'host all postgres all reject' \
  "host myjcard all ${allowed} scram-sha-256" \
  >"$PGDATA/pg_hba.conf"
