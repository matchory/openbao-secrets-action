#!/usr/bin/env bash
# Logs the job in to OpenBao with its GitHub OIDC token, reads the listed KV
# fields and prints them to $GITHUB_OUTPUT as KEY=value lines, every value
# masked. The token is revoked when the script ends, so it never outlives the
# step.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}

for name in INPUT_ROLE INPUT_SECRETS INPUT_ADDRESS; do
  [ -n "${!name:-}" ] || fail "${name#INPUT_} is required"
done
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "no GitHub OIDC token: the job needs permissions: id-token: write"

# Check every line before logging in.
lines=()
while read -r path field name extra; do
  [ -n "$path" ] && [[ $path != \#* ]] || continue
  [ -n "$name" ] && [ -z "$extra" ] || fail "'$path $field $name $extra' is not '<path> <field> <NAME>'"
  # No segment starts with a dot, so `..` can't step out of the KV mount.
  [[ $path =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$ ]] || fail "path '$path' is not a KV path"
  [[ $field =~ ^[A-Za-z0-9_.-]+$ ]] || fail "field '$field' is not a field name"
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || fail "name '$name' is not a variable name"
  lines+=("$path $field $name")
done <<<"$INPUT_SECRETS"
[ "${#lines[@]}" -gt 0 ] || fail "secrets lists nothing"

jwt=$(curl -fsS -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=openbao" | jq -r .value)
echo "::add-mask::$jwt"

# Values travel through the environment and stdin, never a command line.
token=$(JWT=$jwt jq -n '{role: env.INPUT_ROLE, jwt: env.JWT}' |
  curl -fsS --data @- "$INPUT_ADDRESS/v1/auth/jwt-github/login" | jq -r .auth.client_token)
echo "::add-mask::$token"
unset jwt

bao() {
  curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "$token") "$@"
}
trap 'bao -X POST "$INPUT_ADDRESS/v1/auth/token/revoke-self" >/dev/null || true' EXIT

variables=""
for line in "${lines[@]}"; do
  read -r path field name <<<"$line"
  entry=$(bao "$INPUT_ADDRESS/v1/secret/data/$path") || fail "cannot read secret/$path as $INPUT_ROLE"
  value=$(FIELD=$field jq -r '.data.data[env.FIELD] // empty' <<<"$entry")
  [ -n "$value" ] || fail "secret/$path has no field $field"
  # ::add-mask:: masks only a value's first line, and a KEY=value line holds one.
  case $value in *$'\n'* | *$'\r'*) fail "secret/$path $field is multi-line; store it base64" ;; esac
  echo "::add-mask::$value"
  variables+="$name=$value"$'\n'
done

delimiter="EOF_$(openssl rand -hex 16)"
printf 'variables<<%s\n%s%s\n' "$delimiter" "$variables" "$delimiter" >>"$GITHUB_OUTPUT"
echo "Read ${#lines[@]} value(s) from OpenBao as $INPUT_ROLE."
