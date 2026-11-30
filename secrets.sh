#!/usr/bin/env bash
# Logs the job in to OpenBao with its GitHub OIDC token, reads the listed KV
# fields under its own secret/<environment>/apps/<repository_id>/ and prints
# them to $GITHUB_OUTPUT as KEY=value lines, every value masked. The token is revoked when the script ends, so it never outlives the
# step.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}

for name in INPUT_ROLE INPUT_MOUNT INPUT_SECRETS INPUT_ADDRESS; do
  [ -n "${!name:-}" ] || fail "${name#INPUT_} is required"
done
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "no GitHub OIDC token: the job needs permissions: id-token: write"

# Check every line before logging in.
lines=()
while read -r path field name extra; do
  [ -n "$path" ] && [[ $path != \#* ]] || continue
  [ -n "$name" ] && [ -z "$extra" ] || fail "'$path $field $name $extra' is not '<entry> <field> <NAME>'"
  # No segment starts with a dot, so `..` can't step out of the app's path.
  [[ $path =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$ ]] || fail "entry '$path' is not a KV path"
  [[ $field =~ ^[A-Za-z0-9_.-]+$ ]] || fail "field '$field' is not a field name"
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || fail "name '$name' is not a variable name"
  lines+=("$path $field $name")
done <<<"$INPUT_SECRETS"
[ "${#lines[@]}" -gt 0 ] || fail "secrets lists nothing"

jwt=$(curl -fsS -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=openbao" | jq -r .value)
echo "::add-mask::$jwt"

# Values travel through the environment and stdin, never a command line.
login=$(JWT=$jwt jq -n '{role: env.INPUT_ROLE, jwt: env.JWT}' |
  curl -fsS --data @- "$INPUT_ADDRESS/v1/auth/$INPUT_MOUNT/login")
unset jwt
token=$(jq -r .auth.client_token <<<"$login")
echo "::add-mask::$token"
# The role maps these claims into the alias its policy is templated on, so the
# prefix is exactly the path the token may read.
prefix=$(jq -r '.auth.metadata | "\(.environment // "")/apps/\(.repository_id // "")"' <<<"$login")
unset login

bao() {
  curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "$token") "$@"
}
trap 'bao -X POST "$INPUT_ADDRESS/v1/auth/token/revoke-self" >/dev/null || true' EXIT
[[ $prefix =~ ^[a-z]+/apps/[0-9]+$ ]] || fail "$INPUT_ROLE maps no environment and repository_id"

variables=""
for line in "${lines[@]}"; do
  read -r path field name <<<"$line"
  entry=$(bao "$INPUT_ADDRESS/v1/secret/data/$prefix/$path") || fail "cannot read secret/$prefix/$path as $INPUT_ROLE"
  value=$(FIELD=$field jq -r '.data.data[env.FIELD] // empty' <<<"$entry")
  [ -n "$value" ] || fail "secret/$prefix/$path has no field $field"
  # ::add-mask:: masks only a value's first line, and a KEY=value line holds one.
  case $value in *$'\n'* | *$'\r'*) fail "secret/$prefix/$path $field is multi-line; store it base64" ;; esac
  echo "::add-mask::$value"
  variables+="$name=$value"$'\n'
done

delimiter="EOF_$(openssl rand -hex 16)"
printf 'variables<<%s\n%s%s\n' "$delimiter" "$variables" "$delimiter" >>"$GITHUB_OUTPUT"
echo "Read ${#lines[@]} value(s) from OpenBao as $INPUT_ROLE."
