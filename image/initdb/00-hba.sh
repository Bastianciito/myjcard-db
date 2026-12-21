#!/usr/bin/env bash
set -euo pipefail

if [[ "${POSTGRES_USER:-postgres}" != postgres ]]; then
  printf 'error: POSTGRES_USER must be postgres, got %s\n' "$POSTGRES_USER" >&2
  exit 1
fi

allowed="${PG_ALLOWED_CIDR:-samenet}"

reject_cidr() {
  printf 'error: PG_ALLOWED_CIDR %s, got %s\n' "$1" "$allowed" >&2
  exit 1
}

valid_ipv4_cidr() {
  local address="${1%/*}" prefix="${1##*/}" octet
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || return 1
  ((10#$prefix <= 32)) || return 1
  for octet in ${address//./ }; do
    ((10#$octet <= 255)) || return 1
  done
}

valid_ipv6_cidr() {
  local prefix="${1##*/}"
  [[ "$1" =~ ^[0-9A-Fa-f:]*:[0-9A-Fa-f:]*/[0-9]{1,3}$ ]] || return 1
  ((10#$prefix <= 128))
}

case "$allowed" in
  samenet | samehost) ;;
  *)
    valid_ipv4_cidr "$allowed" || valid_ipv6_cidr "$allowed" ||
      reject_cidr 'must be samenet, samehost or one valid CIDR'
    [[ ! "${allowed##*/}" =~ ^0+$ ]] || reject_cidr 'must not allow every address'
    ;;
esac

printf '%s\n' \
  'local all postgres scram-sha-256' \
  'local myjcard all scram-sha-256' \
  'host all postgres all reject' \
  "host myjcard all ${allowed} scram-sha-256" \
  >"$PGDATA/pg_hba.conf"
