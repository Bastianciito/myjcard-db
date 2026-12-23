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

ipv4_words() {
  local octets
  IFS=. read -r -a octets <<<"$1"
  printf '%s %s' "$((octets[0] * 256 + octets[1]))" "$((octets[2] * 256 + octets[3]))"
}

ipv6_words() {
  local address="$1" left="$1" right="" missing group words=()
  if [[ "$address" == *::* ]]; then
    left="${address%%::*}"
    right="${address#*::}"
  fi
  missing=$((8 - $(ipv6_group_count "$left") - $(ipv6_group_count "$right")))
  for group in ${left//:/ }; do words+=("$((16#$group))"); done
  while ((missing-- > 0)); do words+=(0); done
  for group in ${right//:/ }; do words+=("$((16#$group))"); done
  printf '%s' "${words[*]}"
}

cidr_words() {
  if valid_ipv4_cidr "$1"; then ipv4_words "${1%/*}"; else ipv6_words "${1%/*}"; fi
}

cidrs_overlap() {
  local first second bits="${1#*/}" index shift
  read -r -a first <<<"$(cidr_words "$1")"
  read -r -a second <<<"$(cidr_words "$2")"
  ((${#first[@]} == ${#second[@]})) || return 1
  if ((${2#*/} < bits)); then bits="${2#*/}"; fi
  for ((index = 0; bits > 0; index++, bits -= 16)); do
    shift=$((bits >= 16 ? 0 : 16 - bits))
    (((first[index] >> shift) == (second[index] >> shift))) || return 1
  done
}

require_separate_origins() {
  local allowed metrics
  allowed="$(allowed_cidr)" || return 1
  metrics="$(metrics_cidr)" || return 1
  [[ -n "$metrics" ]] || return 0
  case "$allowed" in
    samenet | samehost)
      input_error "PG_ALLOWED_CIDR must be one valid CIDR when PG_METRICS_CIDR is set, got ${allowed}"
      return 1
      ;;
  esac
  if cidrs_overlap "$allowed" "$metrics"; then
    input_error "PG_ALLOWED_CIDR and PG_METRICS_CIDR must not overlap, got ${allowed} and ${metrics}"
    return 1
  fi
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
  require_separate_origins || return 1
  for name in "${password_variables[@]}"; do
    read_secret "$name" >/dev/null || return 1
  done
}
