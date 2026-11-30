#!/usr/bin/env bash
# Logs the job in to OpenBao with its GitHub OIDC token, reads KV fields under
# its own secret/<environment>/apps/<repository_id>/ (the listed ones, or every
# entry there) and prints them to $GITHUB_OUTPUT in the dotenv form
# docker-swarm-deployment-action reads, every value masked. The token is
# revoked when the script ends, so it never outlives the step.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}

for name in INPUT_ROLE INPUT_MOUNT INPUT_ADDRESS; do
  [ -n "${!name:-}" ] || fail "${name#INPUT_} is required"
done
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "no GitHub OIDC token: the job needs permissions: id-token: write"

# No segment starts with a dot, so `..` can't step out of the app's path.
entry_re='^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$'
name_re='^[A-Za-z_][A-Za-z0-9_]*$'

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

# No list: every entry directly under the prefix. A field `value` is returned
# as the entry's name (app-key -> APP_KEY), any other field as
# <ENTRY>_<FIELD>.
if [ "${#lines[@]}" -eq 0 ]; then
  keys=$(bao -X LIST "$INPUT_ADDRESS/v1/secret/metadata/$prefix/") || fail "nothing under secret/$prefix/, or no list on it"
  while read -r path; do
    [[ $path == */ ]] && continue
    [[ $path =~ $entry_re ]] || fail "entry '$path' is not a KV path"
    entry=$(bao "$INPUT_ADDRESS/v1/secret/data/$prefix/$path") || fail "cannot read secret/$prefix/$path as $INPUT_ROLE"
    base=$(tr 'a-z.-' 'A-Z__' <<<"$path")
    while read -r field; do
      if [ "$field" = value ]; then name=$base; else name=${base}_$(tr 'a-z.-' 'A-Z__' <<<"$field"); fi
      [[ $name =~ $name_re ]] || fail "secret/$prefix/$path $field gives '$name', not a variable name"
      lines+=("$path $field $name")
    done < <(jq -r '.data.data | keys[]' <<<"$entry")
  done < <(jq -r '.data.keys[]' <<<"$keys")
  [ "${#lines[@]}" -gt 0 ] || fail "nothing under secret/$prefix/"
fi

variables=""
for line in "${lines[@]}"; do
  read -r path field name <<<"$line"
  entry=$(bao "$INPUT_ADDRESS/v1/secret/data/$prefix/$path") || fail "cannot read secret/$prefix/$path as $INPUT_ROLE"
  # The trailing x keeps a value's own trailing newlines from $( ).
  value=$(FIELD=$field jq -j '.data.data[env.FIELD] // empty' <<<"$entry"; printf x)
  value=${value%x}
  [ -n "$value" ] || fail "secret/$prefix/$path has no field $field"
  case $value in
    *$'\n'* | *$'\r'*)
      # ::add-mask:: masks one line, so each line gets its own.
      while IFS= read -r part || [ -n "$part" ]; do
        part=${part%$'\r'}
        [ -z "$part" ] || echo "::add-mask::$part"
      done <<<"$value"
      # docker-swarm-deployment-action's heredoc form. The newline before the
      # delimiter is the form's, so a value's own trailing newline survives.
      delimiter="EOF_$(openssl rand -hex 16)"
      variables+="$name<<$delimiter"$'\n'"$value"$'\n'"$delimiter"$'\n'
      ;;
    *)
      echo "::add-mask::$value"
      variables+="$name=$value"$'\n'
      ;;
  esac
done

delimiter="EOF_$(openssl rand -hex 16)"
printf 'variables<<%s\n%s%s\n' "$delimiter" "$variables" "$delimiter" >>"$GITHUB_OUTPUT"
echo "Read ${#lines[@]} value(s) from OpenBao as $INPUT_ROLE."
