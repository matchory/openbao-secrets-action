#!/usr/bin/env bash
# Runs secrets.sh against a stub curl.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
failures=0

# $1: the secrets input, $2 the login's metadata. KV entries the stub knows,
# under staging/apps/42/: app-key {value}, key {key, key_id},
# multi {value: two lines and a trailing newline}, gone (deleted), and a
# folder sub/; unlisted: cr {value: two lines split by a lone carriage
# return} and denied (403). Reads answer with their status, as curl -w does.
run() {
  local dir metadata=${2:-'{"environment":"staging","repository_id":"42"}'}
  dir=$(mktemp -d)
  mkdir "$dir/bin"
  : >"$dir/curl.log"
  cat >"$dir/bin/curl" <<EOF
#!/usr/bin/env bash
url="\${@: -1}"
echo "\$url" >>"$dir/curl.log"
case "\$url" in
  *audience=*) echo '{"value":"gh-jwt"}' ;;
  */auth/github-actions/login) cat >/dev/null; echo '{"auth":{"client_token":"bao-token","metadata":$metadata}}' ;;
  */data/staging/apps/42/key) printf '%s\n200' '{"data":{"data":{"key":"a2V5+/a=","key_id":"staging-1"},"metadata":{"version":3}}}' ;;
  */data/staging/apps/42/multi) printf '%s\n200' '{"data":{"data":{"value":"one\ntwo\n"},"metadata":{"version":1}}}' ;;
  */data/staging/apps/42/app-key) printf '%s\n200' '{"data":{"data":{"value":"k=1"},"metadata":{"version":2}}}' ;;
  */data/staging/apps/42/cr) printf '%s\n200' '{"data":{"data":{"value":"one\rtwo"},"metadata":{"version":1}}}' ;;
  */data/staging/apps/42/denied) printf '%s\n403' '{"errors":["permission denied"]}' ;;
  */metadata/staging/apps/42/) echo '{"data":{"keys":["app-key","gone","key","multi","sub/"]}}' ;;
  */data/*) printf '%s\n404' '{"errors":[]}' ;;
  *) echo '{}' ;;
esac
EOF
  chmod +x "$dir/bin/curl"
  : >"$dir/output"
  set +e
  : >"$dir/summary"
  PATH="$dir/bin:$PATH" GITHUB_OUTPUT="$dir/output" GITHUB_STEP_SUMMARY="$dir/summary" \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example/?x=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=req \
    INPUT_ROLE="${role-my-app}" INPUT_MOUNT=github-actions INPUT_SECRETS="$1" \
    INPUT_PATH="${path-"{environment}/apps/{repository_id}"}" INPUT_KV_MOUNT="${kv_mount:-secret}" INPUT_AUDIENCE="${audience:-openbao}" INPUT_ENV_FILE="${with_env_file:-false}" RUNNER_TEMP="$dir" INPUT_ADDRESS="${address-https://openbao.test}" BAO_ADDR="${bao_addr:-}" \
    "$root/secrets.sh" >"$dir/stdout" 2>&1
  status=$?
  set -e
  # The output without its random heredoc delimiter lines; inner delimiters
  # read as EOF.
  output=$(sed '1d;$d' "$dir/output" | sed -E 's/EOF_[0-9a-f]{32}/EOF/g')
  stdout=$(cat "$dir/stdout")
  summary=$(cat "$dir/summary")
  # The env file, sourced in a clean sh: each variable as `NAME=<value as JSON>`.
  env_file=$(sed -n 's/^env-file=//p' "$dir/output")
  env_mode="" sourced=""
  if [ -n "$env_file" ]; then
    env_mode=$(stat -c %a "$env_file" 2>/dev/null || stat -f %Lp "$env_file")
    # shellcheck disable=SC2016 # expanded by the clean shell, not here
    sourced=$(env -i PATH="$PATH" sh -c '. "$1"; for n in APP_KEY KEY_KEY KEY_KEY_ID MULTI; do eval "v=\${$n}"; printf "%s=%s\n" "$n" "$(printf %s "$v" | jq -Rs .)"; done' _ "$env_file")
  fi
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

run $'key key HASH_KEY\n# a comment\n\nkey key_id HASH_KEY_ID'
check "it returns each field under its name, = and all" "$output" $'HASH_KEY=a2V5+/a=\nHASH_KEY_ID=staging-1'
check "it masks every value" "$(grep -cxF -e '::add-mask::a2V5+/a=' -e '::add-mask::staging-1' <<<"$stdout")" 2
check "it logs in on the mount" "$(grep -c 'auth/github-actions/login$' <<<"$calls")" 1
check "it reads under the login's environment and repository" "$(grep -c 'secret/data/staging/apps/42/key$' <<<"$calls")" 1
check "it revokes its token" "$(grep -c 'revoke-self$' <<<"$calls")" 1

run 'key missing NAME'
check "a missing field stops the step" "$status" 1
check "and the token is still revoked" "$(grep -c 'revoke-self$' <<<"$calls")" 1

run 'other key NAME'
check "a missing entry stops the step" "$status" 1

run 'multi value NAME'
check "a multi-line value goes out as a heredoc, trailing newline and all" "$output" $'NAME<<EOF\none\ntwo\n\nEOF'
check "each of its lines is masked" "$(grep -cxF -e '::add-mask::one' -e '::add-mask::two' <<<"$stdout")" 2

run 'cr value NAME'
check "a lone carriage return splits a line for masking" "$(grep -cxF -e '::add-mask::one' -e '::add-mask::two' <<<"$stdout")" 2

run $'key key NAME\nkey key_id NAME'
check "two values under one name stop the step" "$status" 1

run ''
check "no list returns every entry: value as the name, other fields suffixed" "$output" $'APP_KEY=k=1\nKEY_KEY=a2V5+/a=\nKEY_KEY_ID=staging-1\nMULTI<<EOF\none\ntwo\n\nEOF'
check "it lists only its own prefix" "$(grep -c 'secret/metadata/staging/apps/42/$' <<<"$calls")" 1
check "a deleted entry is skipped with a warning" "$(grep -c '::warning::secret/staging/apps/42/gone is deleted' <<<"$stdout")" 1
check "the summary names each variable, its source and version, never a value" "$summary" $'### OpenBao: 4 value(s) from `secret/staging/apps/42/`\n\n| Variable | Entry | Field | Version |\n|---|---|---|---|\n| `APP_KEY` | `app-key` | `value` | 2 |\n| `KEY_KEY_ID` | `key` | `key_id` | 3 |\n| `KEY_KEY` | `key` | `key` | 3 |\n| `MULTI` | `multi` | `value` | 1 |'
check "the log names the variables" "$(grep -c '^Read 4 value(s) from OpenBao as my-app: APP_KEY, KEY_KEY, KEY_KEY_ID, MULTI.$' <<<"$stdout")" 1

run 'gone value NAME'
check "a listed entry that is deleted stops the step" "$status" 1

run 'denied value NAME'
check "an entry it may not read stops the step" "$status" 1
check "with the HTTP status" "$(grep -c 'HTTP 403' <<<"$stdout")" 1

run '../sys key NAME'
check "a path stepping out of the mount stops the step" "$status" 1
check "before logging in" "$calls" ""

run 'key key 1NAME'
check "a bad variable name stops the step" "$status" 1

run 'key key'
check "a line without a name stops the step" "$status" 1

run 'key key NAME' '{"role":"my-app"}'
check "a login without the mapped claims stops the step" "$status" 1
check "before reading anything" "$(grep -c 'secret/data' <<<"$calls")" 0

with_env_file=true run ''
check "the env file is readable by its owner only" "$env_mode" 600
check "sourcing it gives each value back exactly, = and newlines included" "$sourced" $'APP_KEY="k=1"\nKEY_KEY="a2V5+/a="\nKEY_KEY_ID="staging-1"\nMULTI="one\\ntwo\\n"'
check "and the output names it" "$([ -n "$env_file" ] && echo yes)" yes

run ''
check "without env-file there is none" "$env_file" ""

with_env_file=yes run ''
check "an env-file other than true or false stops the step" "$status" 1
check "before logging in" "$calls" ""

run '# only a comment' '{"environment":"production","repository_id":"42"}'
check "nothing under the prefix stops the step" "$status" 1

address='' bao_addr=https://bao.env.test run 'key key NAME'
check "without an address input it uses BAO_ADDR" "$(grep -c '^https://bao.env.test/v1/auth/github-actions/login$' <<<"$calls")" 1

bao_addr=https://bao.env.test run 'key key NAME'
check "an address input wins over BAO_ADDR" "$(grep -c '^https://openbao.test/v1/auth/github-actions/login$' <<<"$calls")" 1

address='' run 'key key NAME'
check "neither address nor BAO_ADDR stops the step" "$status" 1
check "before logging in" "$calls" ""
check "and says where the address comes from" "$(grep -c 'BAO_ADDR' <<<"$stdout")" 1

path=staging/apps/42 run 'key key NAME' '{}'
check "a path without placeholders needs no metadata" "$output" 'NAME=a2V5+/a='

run 'key key NAME' '{"environment":"../x","repository_id":"42"}'
check "a metadata value that is not one path segment stops the step" "$status" 1
check "before reading anything" "$(grep -c '/data/' <<<"$calls")" 0

path='../{environment}' run 'key key NAME'
check "a path stepping out of the mount stops the step" "$status" 1
check "before logging in" "$calls" ""

path='' run 'key key NAME'
check "an empty path stops the step" "$status" 1
check "before logging in" "$calls" ""

role='' run 'key key NAME'
check "an empty role stops the step" "$status" 1
check "before logging in" "$calls" ""

kv_mount=kv/apps run 'key key NAME'
check "it reads from the KV mount" "$(grep -c '/v1/kv/apps/data/staging/apps/42/key$' <<<"$calls")" 1
check "and names it in the summary" "$(grep -c 'kv/apps/staging/apps/42/' <<<"$summary")" 1

audience=bao.example run 'key key NAME'
check "it asks GitHub for a token for the audience" "$(grep -c '&audience=bao.example$' <<<"$calls")" 1

[ "$failures" -eq 0 ] || exit 1
