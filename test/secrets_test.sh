#!/usr/bin/env bash
# Runs secrets.sh against a stub curl.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
failures=0

# $1: the secrets input. KV entries the stub knows: apps/x/key {key, key_id},
# apps/x/multi {value: two lines}.
run() {
  local dir
  dir=$(mktemp -d)
  mkdir "$dir/bin"
  : >"$dir/curl.log"
  cat >"$dir/bin/curl" <<EOF
#!/usr/bin/env bash
url="\${@: -1}"
echo "\$url" >>"$dir/curl.log"
case "\$url" in
  *audience=openbao) echo '{"value":"gh-jwt"}' ;;
  */auth/jwt-github/login) cat >/dev/null; echo '{"auth":{"client_token":"bao-token"}}' ;;
  */secret/data/apps/x/key) echo '{"data":{"data":{"key":"a2V5+/a=","key_id":"staging-1"}}}' ;;
  */secret/data/apps/x/multi) echo '{"data":{"data":{"value":"one\ntwo"}}}' ;;
  */secret/data/*) exit 22 ;;
  *) echo '{}' ;;
esac
EOF
  chmod +x "$dir/bin/curl"
  : >"$dir/output"
  set +e
  PATH="$dir/bin:$PATH" GITHUB_OUTPUT="$dir/output" \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example/?x=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=req \
    INPUT_ROLE=x-staging INPUT_SECRETS="$1" INPUT_ADDRESS=https://openbao.test \
    "$root/secrets.sh" >"$dir/stdout" 2>&1
  status=$?
  set -e
  # The output without its random heredoc delimiter lines.
  output=$(sed '1d;$d' "$dir/output")
  stdout=$(cat "$dir/stdout")
  calls=$(cat "$dir/curl.log")
  rm -rf "$dir"
}

check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected '$3', got '$2'"
    failures=$((failures + 1))
  fi
}

run $'apps/x/key key HASH_KEY\n# a comment\n\napps/x/key key_id HASH_KEY_ID'
check "it returns each field under its name, = and all" "$output" $'HASH_KEY=a2V5+/a=\nHASH_KEY_ID=staging-1'
check "it masks every value" "$(grep -cxF -e '::add-mask::a2V5+/a=' -e '::add-mask::staging-1' <<<"$stdout")" 2
check "it logs in as the role" "$(grep -c 'auth/jwt-github/login$' <<<"$calls")" 1
check "it revokes its token" "$(grep -c 'revoke-self$' <<<"$calls")" 1

run 'apps/x/key missing NAME'
check "a missing field stops the step" "$status" 1
check "and the token is still revoked" "$(grep -c 'revoke-self$' <<<"$calls")" 1

run 'apps/x/other key NAME'
check "a missing entry stops the step" "$status" 1

run 'apps/x/multi value NAME'
check "a multi-line value stops the step" "$status" 1

run 'apps/../sys key NAME'
check "a path stepping out of the mount stops the step" "$status" 1
check "before logging in" "$calls" ""

run 'apps/x/key key 1NAME'
check "a bad variable name stops the step" "$status" 1

run 'apps/x/key key'
check "a line without a name stops the step" "$status" 1

run '# only a comment'
check "an empty list stops the step" "$status" 1

[ "$failures" -eq 0 ] || exit 1
