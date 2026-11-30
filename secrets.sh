#!/usr/bin/env bash
# Logs the job in to OpenBao with its GitHub OIDC token, reads KV v2 fields
# under one path (the listed ones, or every entry there) and prints them to
# $GITHUB_OUTPUT as dotenv lines, every value masked. The token is revoked
# when the script ends, so it never outlives the step.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}

for name in INPUT_ROLE INPUT_MOUNT INPUT_AUDIENCE INPUT_KV_MOUNT INPUT_PATH; do
  [ -n "${!name:-}" ] || fail "${name#INPUT_} is required"
done
# The address input, else BAO_ADDR from the job's environment, as the bao CLI reads it.
INPUT_ADDRESS=${INPUT_ADDRESS:-${BAO_ADDR:-}}
[ -n "$INPUT_ADDRESS" ] || fail "no OpenBao address: set the address input or BAO_ADDR"
[[ ${INPUT_ENV_FILE:-false} =~ ^(true|false)$ ]] || fail "env-file is '$INPUT_ENV_FILE', not true or false"
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "no GitHub OIDC token: the job needs permissions: id-token: write"

# No segment starts with a dot, so `..` can't step out of the app's path.
entry_re='^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$'
name_re='^[A-Za-z_][A-Za-z0-9_]*$'
[[ $INPUT_KV_MOUNT =~ $entry_re ]] || fail "kv-mount '$INPUT_KV_MOUNT' is not a mount path"
# {key} placeholders are filled from the login's metadata; checked with each as one segment.
[[ $(sed -E 's/\{[A-Za-z0-9_]+\}/x/g' <<<"$INPUT_PATH") =~ $entry_re ]] ||
  fail "path '$INPUT_PATH' is not a KV path"

# Check every line before logging in.
lines=()
while read -r path field name extra; do
  [ -n "$path" ] && [[ $path != \#* ]] || continue
  [ -n "$name" ] && [ -z "$extra" ] || fail "'$path $field $name $extra' is not '<entry> <field> <NAME>'"
  [[ $path =~ $entry_re ]] || fail "entry '$path' is not a KV path"
  [[ $field =~ ^[A-Za-z0-9_.-]+$ ]] || fail "field '$field' is not a field name"
  [[ $name =~ $name_re ]] || fail "name '$name' is not a variable name"
  lines+=("$path $field $name")
done <<<"${INPUT_SECRETS:-}"

jwt=$(curl -fsS -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$(jq -rn 'env.INPUT_AUDIENCE | @uri')" | jq -r .value)
echo "::add-mask::$jwt"

# Values travel through the environment and stdin, never a command line.
login=$(JWT=$jwt jq -n '{role: env.INPUT_ROLE, jwt: env.JWT}' |
  curl -fsS --data @- "$INPUT_ADDRESS/v1/auth/$INPUT_MOUNT/login")
unset jwt
token=$(jq -r .auth.client_token <<<"$login")
echo "::add-mask::$token"

bao() {
  curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "$token") "$@"
}
trap 'bao -X POST "$INPUT_ADDRESS/v1/auth/token/revoke-self" >/dev/null || true' EXIT

# Sets entries[$1] to the entry's JSON. Returns 2 when its current version is
# deleted (KV keeps the metadata, so LIST still shows it); fails otherwise.
read_entry() {
  local response status
  response=$(curl -sS -w '\n%{http_code}' -H @<(printf 'X-Vault-Token: %s\n' "$token") \
    "$INPUT_ADDRESS/v1/$INPUT_KV_MOUNT/data/$prefix/$1") || fail "cannot reach OpenBao reading $INPUT_KV_MOUNT/$prefix/$1"
  status=${response##*$'\n'}
  case $status in
    200) entries[$1]=${response%$'\n'*} ;;
    404) return 2 ;;
    *) fail "cannot read $INPUT_KV_MOUNT/$prefix/$1 as $INPUT_ROLE (HTTP $status)" ;;
  esac
}

# A role's claim_mappings put claims in the metadata, so a policy templated on
# the same metadata lets the token read exactly the path filled in here.
prefix=$INPUT_PATH
while [[ $prefix =~ \{([A-Za-z0-9_]+)\} ]]; do
  key=${BASH_REMATCH[1]}
  value=$(KEY=$key jq -r '.auth.metadata[env.KEY] // empty' <<<"$login")
  [[ $value =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] ||
    fail "path needs {$key}, but $INPUT_ROLE's login metadata has '$value' for it, not one path segment"
  prefix=${prefix//"{$key}"/$value}
done
unset login

# No list: every entry directly under the prefix. A field `value` is returned
# as the entry's name (app-key -> APP_KEY), any other field as
# <ENTRY>_<FIELD>.
declare -A entries=()
if [ "${#lines[@]}" -eq 0 ]; then
  keys=$(bao -X LIST "$INPUT_ADDRESS/v1/$INPUT_KV_MOUNT/metadata/$prefix/") || fail "nothing under $INPUT_KV_MOUNT/$prefix/, or no list on it"
  while read -r path; do
    [[ $path == */ ]] && continue
    [[ $path =~ $entry_re ]] || fail "entry '$path' is not a KV path"
    # A deleted entry has no value to hand over, and shouldn't stop every run.
    read_entry "$path" || { echo "::warning::$INPUT_KV_MOUNT/$prefix/$path is deleted; skipped"; continue; }
    base=$(tr 'a-z.-' 'A-Z__' <<<"$path")
    while read -r field; do
      if [ "$field" = value ]; then name=$base; else name=${base}_$(tr 'a-z.-' 'A-Z__' <<<"$field"); fi
      [[ $name =~ $name_re ]] || fail "$INPUT_KV_MOUNT/$prefix/$path $field gives '$name', not a variable name"
      lines+=("$path $field $name")
    done < <(jq -r '.data.data | keys[]' <<<"${entries[$path]}")
  done < <(jq -r '.data.keys[]' <<<"$keys")
  [ "${#lines[@]}" -gt 0 ] || fail "nothing under $INPUT_KV_MOUNT/$prefix/"
fi

variables=""
exports=""
summary=""
declare -A names=()
for line in "${lines[@]}"; do
  read -r path field name <<<"$line"
  [ -z "${names[$name]:-}" ] || fail "$name comes from both ${names[$name]} and $path $field"
  names[$name]="$path $field"
  if [ -z "${entries[$path]:-}" ]; then
    read_entry "$path" || fail "$INPUT_KV_MOUNT/$prefix/$path does not exist or is deleted"
  fi
  entry=${entries[$path]}
  # The trailing x keeps a value's own trailing newlines from $( ).
  value=$(FIELD=$field jq -j '.data.data[env.FIELD] // empty' <<<"$entry"; printf x)
  value=${value%x}
  [ -n "$value" ] || fail "$INPUT_KV_MOUNT/$prefix/$path has no field $field"
  summary+="| \`$name\` | \`$path\` | \`$field\` | $(jq -r '.data.metadata.version // "?"' <<<"$entry") |"$'\n'
  case $value in
    *$'\n'* | *$'\r'*)
      # ::add-mask:: masks one line, so each line gets its own. The runner
      # breaks its output at a lone \r too, so that splits a line here as well.
      while IFS= read -r part || [ -n "$part" ]; do
        [ -z "$part" ] || echo "::add-mask::$part"
      done <<<"${value//$'\r'/$'\n'}"
      # The heredoc form $GITHUB_ENV uses. The newline before the delimiter is
      # the form's, so a value's own trailing newline survives.
      delimiter="EOF_$(openssl rand -hex 16)"
      variables+="$name<<$delimiter"$'\n'"$value"$'\n'"$delimiter"$'\n'
      ;;
    *)
      echo "::add-mask::$value"
      variables+="$name=$value"$'\n'
      ;;
  esac
  # Single quotes, each ' as '\'': any POSIX shell, sh included, reads the value
  # back byte for byte; bash's %q writes $'…', which sh takes literally.
  quoted=${value//\'/\'\\\'\'}
  exports+="export $name='$quoted'"$'\n'
done

delimiter="EOF_$(openssl rand -hex 16)"
printf 'variables<<%s\n%s%s\n' "$delimiter" "$variables" "$delimiter" >>"$GITHUB_OUTPUT"
if [ "${INPUT_ENV_FILE:-false}" = true ]; then
  # Created 0600 before anything is written; the runner's temp dir goes with the job.
  file=$(umask 077 && mktemp "${RUNNER_TEMP:-/tmp}/openbao.XXXXXXXX")
  printf '%s' "$exports" >"$file"
  echo "env-file=$file" >>"$GITHUB_OUTPUT"
fi
echo "Read ${#lines[@]} value(s) from OpenBao as $INPUT_ROLE: $(printf '%s\n' "${!names[@]}" | LC_ALL=C sort | paste -sd, - | sed 's/,/, /g')."
# Names, sources and KV versions only: which version a run got, no values.
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    # shellcheck disable=SC2016 # Markdown backticks, not a command
    printf '### OpenBao: %s value(s) from `%s/%s/`\n\n' "${#lines[@]}" "$INPUT_KV_MOUNT" "$prefix"
    printf '| Variable | Entry | Field | Version |\n|---|---|---|---|\n'
    LC_ALL=C sort <<<"${summary%$'\n'}"
  } >>"$GITHUB_STEP_SUMMARY"
fi
