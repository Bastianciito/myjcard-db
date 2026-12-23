initdb_marker="${PGDATA:?}/myjcard-initdb-complete"
password_variables=(
  POSTGRES_PASSWORD
  MYJCARD_OWNER_PASSWORD
  MYJCARD_APP_PASSWORD
  MYJCARD_RO_PASSWORD
  MYJCARD_BACKUP_PASSWORD
  MYJCARD_METRICS_PASSWORD
)

input_error() {
  printf 'error: %s\n' "$1" >&2
  return 1
}

require_postgres_superuser() {
  [[ "${POSTGRES_USER:-postgres}" == postgres ]] ||
    input_error "POSTGRES_USER must be postgres, got ${POSTGRES_USER}"
}

valid_prefix() {
  [[ "$1" =~ ^(0|[1-9][0-9]{0,2})$ ]] && ((10#$1 <= $2))
}

valid_ipv4_cidr() {
  local octets prefix octet
  [[ "$1" =~ ^([0-9.]+)/([0-9]+)$ ]] || return 1
  octets="${BASH_REMATCH[1]}"
  prefix="${BASH_REMATCH[2]}"
  valid_prefix "$prefix" 32 || return 1
  [[ "$octets" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  for octet in ${octets//./ }; do
    [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] && ((10#$octet <= 255)) || return 1
  done
}

ipv6_group_count() {
  local groups="$1" group count=0
  if [[ -z "$groups" ]]; then
    printf '0'
    return 0
  fi
  [[ "$groups" != :* && "$groups" != *: && "$groups" != *::* ]] || return 1
  for group in ${groups//:/ }; do
    [[ "$group" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    count=$((count + 1))
  done
  printf '%s' "$count"
}

valid_ipv6_cidr() {
  local address prefix left right
  [[ "$1" =~ ^([0-9A-Fa-f:]+)/([0-9]+)$ ]] || return 1
  address="${BASH_REMATCH[1]}"
  prefix="${BASH_REMATCH[2]}"
  valid_prefix "$prefix" 128 || return 1
  if [[ "$address" == *::* ]]; then
    [[ "${address#*::}" != *::* ]] || return 1
    left="$(ipv6_group_count "${address%%::*}")" || return 1
    right="$(ipv6_group_count "${address#*::}")" || return 1
    ((left + right <= 7))
  else
    left="$(ipv6_group_count "$address")" || return 1
    ((left == 8))
  fi
}

require_bounded_cidr() {
  local name="$1" expected="$2" cidr="$3"
  if ! valid_ipv4_cidr "$cidr" && ! valid_ipv6_cidr "$cidr"; then
    input_error "${name} must be ${expected}, got ${cidr}"
    return 1
  fi
  if [[ "${cidr##*/}" == 0 ]]; then
    input_error "${name} must not allow every address, got ${cidr}"
    return 1
  fi
}

allowed_cidr() {
  local allowed="${PG_ALLOWED_CIDR:-samenet}"
  case "$allowed" in
    samenet | samehost) ;;
    *) require_bounded_cidr PG_ALLOWED_CIDR "samenet, samehost or one valid CIDR" "$allowed" || return 1 ;;
  esac
  printf '%s' "$allowed"
}

metrics_cidr() {
  local metrics="${PG_METRICS_CIDR:-}"
  if [[ -n "$metrics" ]]; then
    require_bounded_cidr PG_METRICS_CIDR "one valid CIDR" "$metrics" || return 1
  fi
  printf '%s' "$metrics"
}

read_secret() {
  local name="$1"
  local file_name="${1}_FILE"
  local value="${!name:-}"
  local file="${!file_name:-}"
  if [[ -n "$value" && -n "$file" ]]; then
    input_error "${name} and ${file_name} are mutually exclusive"
    return 1
  fi
  if [[ -n "$file" ]]; then
    if [[ ! -r "$file" ]]; then
      input_error "${file_name} points to an unreadable file"
      return 1
    fi
    value="$(<"$file")"
  fi
  if [[ -z "$value" ]]; then
    input_error "set ${name} or ${file_name}"
    return 1
  fi
  printf '%s' "$value"
}

validate_inputs() {
  local name
  require_postgres_superuser || return 1
  allowed_cidr >/dev/null || return 1
  metrics_cidr >/dev/null || return 1
  for name in "${password_variables[@]}"; do
    read_secret "$name" >/dev/null || return 1
  done
}
