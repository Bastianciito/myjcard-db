#!/usr/bin/env bash
set -euo pipefail

source /usr/local/lib/myjcard/inputs.sh

require_postgres_superuser
require_separate_origins
allowed="$(allowed_cidr)"
metrics="$(metrics_cidr)"
metrics_rules=('host all myjcard_metrics all reject')
if [[ -n "$metrics" ]]; then
  metrics_rules=("host myjcard myjcard_metrics ${metrics} scram-sha-256" "${metrics_rules[@]}")
fi

printf '%s\n' \
  'local all postgres scram-sha-256' \
  'local myjcard all scram-sha-256' \
  'host all postgres all reject' \
  "${metrics_rules[@]}" \
  'host myjcard myjcard_app 127.0.0.1/32 scram-sha-256' \
  'host myjcard myjcard_app ::1/128 scram-sha-256' \
  "host myjcard all ${allowed} scram-sha-256" \
  >"$PGDATA/pg_hba.conf"
