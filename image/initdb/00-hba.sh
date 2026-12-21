#!/usr/bin/env bash
set -euo pipefail

allowed="${PG_ALLOWED_CIDR:-samenet}"
ipv4_cidr='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
ipv6_cidr='^[0-9A-Fa-f:.]+/[0-9]{1,3}$'

case "$allowed" in
  samenet | samehost) ;;
  *)
    if [[ ! "$allowed" =~ $ipv4_cidr && ! "$allowed" =~ $ipv6_cidr ]]; then
      printf 'error: PG_ALLOWED_CIDR must be samenet, samehost or one CIDR, got %s\n' "$allowed" >&2
      exit 1
    fi
    if [[ "${allowed##*/}" =~ ^0+$ ]]; then
      printf 'error: PG_ALLOWED_CIDR must not allow every address, got %s\n' "$allowed" >&2
      exit 1
    fi
    ;;
esac

printf '%s\n' \
  'local all all scram-sha-256' \
  'host all postgres all reject' \
  "host all all ${allowed} scram-sha-256" \
  >"$PGDATA/pg_hba.conf"
