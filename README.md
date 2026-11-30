# openbao-secrets-action

Gives a deploy job its application's secrets from OpenBao instead of GitHub
secrets, which nobody can read back.

The action logs the job in to OpenBao with its GitHub OIDC token as the
shared role `app-secrets`, reads the listed fields from the job's own
`secret/<environment>/apps/<repository_id>/` and returns them as dotenv
lines for the step that deploys. The prefix comes from the login,
so one list serves every environment and no workflow can name another
repository's path. Every value is masked, and the token is revoked when the
step ends. The platform side (the role, onboarding, the tailnet grant) is
described in `docs/openbao.md` ("Applications and secrets") in
`matchory/platform`.

## Usage

```yaml
permissions:
  id-token: write   # the GitHub OIDC token OpenBao logs the job in with

steps:
  # Join the tailnet first.
  # The job runs in its environment (`staging` or `production`).
  # Every entry under the job's own path: app-key {value} -> APP_KEY.
  - id: openbao
    uses: matchory/openbao-secrets-action@<sha> # v1.0.0

  # Only the step that needs the values gets them.
  - uses: <your deploy action>
    with:
      variables: |-
        API_IMAGE=${{ inputs.api-image }}
        ${{ steps.openbao.outputs.variables }}
```

| Input | |
|---|---|
| `secrets` | empty (the default): every entry directly under `secret/<environment>/apps/<repository_id>/`. A field `value` comes back as the entry's name (`app-key` → `APP_KEY`), any other field as `<ENTRY>_<FIELD>` (`hash-key` `key_id` → `HASH_KEY_KEY_ID`). Otherwise one value per line, `<entry> <field> <NAME>`: the entry under that path, the field, and the name it is returned under, for names the convention doesn't give. `#` starts a comment |
| `role` | `app-secrets` by default |
| `mount` | the JWT auth mount, `jwt-github-apps` by default |
| `address` | OpenBao, `https://openbao.skate-forel.ts.net` by default |
| `env-file` | `true`: also write the values as `export NAME=…` lines to a file only the job's user can read, and return its path as the `env-file` output. `false` by default |

Output: `variables`, the values as dotenv lines: `NAME=value`, or a heredoc
(`NAME<<EOF_…`, the form GitHub's own `$GITHUB_ENV` uses) for a multi-line
value such as a PEM key, which arrives byte for byte, line endings included,
where the consumer reads that form. Every value
is masked, a multi-line one line by line.

A script step that needs the values in its environment, rather than an
action input, sources the file (the directive keeps actionlint's shellcheck from
following a path only known at run time):

```yaml
  - id: openbao
    uses: matchory/openbao-secrets-action@<sha> # v1.1.0
    with:
      env-file: true

  - run: |
      set -a
      # shellcheck source=/dev/null
      . "$ENV_FILE"
      set +a
      ./converge
    env:
      ENV_FILE: ${{ steps.openbao.outputs.env-file }}
```

Unlike `$GITHUB_ENV`, nothing puts the values in every later step's
environment. The file itself stays in the runner's temp directory until the
job ends, and every later step runs as the same user, third-party actions
included, so the last step that needs it can remove it (`rm "$ENV_FILE"`).

The step summary lists each variable with the entry, field and KV version it
came from, so a run shows which version a deploy got; the log names the
variables. Neither shows a value.

The job's runner needs a tailnet grant to `svc:openbao:443`. A missing entry or
field stops the step, and so do an empty path and two values under one name.
Reading every entry, the action skips one whose current version is deleted,
with a warning; a listed one stops the step. Run the action after the
third-party steps that don't need the values, and pass its output only to the
step that does.

## Releases

Consumers pin a release's commit with its tag as a comment
(`@<sha> # v1.2.0`), which Dependabot keeps current. A change that breaks a
consumer's `secrets` list is a new major version.

## Test

```sh
test/secrets_test.sh
```
