# openbao-secrets-action

Gives a Swarm deploy its application's secrets from OpenBao instead of GitHub
secrets, which nobody can read back.

The action logs the job in to OpenBao with its GitHub OIDC token as the
shared role `app-secrets`, reads the listed fields from the job's own
`secret/<environment>/apps/<repository_id>/` and returns them as `NAME=value`
lines for `docker-swarm-deployment-action`. The prefix comes from the login,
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

  - uses: matchory/docker-swarm-deployment-action@<sha>
    with:
      # extra-variables outranks every other source, including a leftover
      # GitHub secret of the same name.
      extra-variables: |-
        API_IMAGE=${{ inputs.api-image }}
        ${{ steps.openbao.outputs.variables }}
```

| Input | |
|---|---|
| `secrets` | empty (the default): every entry directly under `secret/<environment>/apps/<repository_id>/`. A field `value` comes back as the entry's name (`app-key` → `APP_KEY`), any other field as `<ENTRY>_<FIELD>` (`hash-key` `key_id` → `HASH_KEY_KEY_ID`). Otherwise one value per line, `<entry> <field> <NAME>`: the entry under that path, the field, and the name it is returned under, for names the convention doesn't give. `#` starts a comment |
| `role` | `app-secrets` by default |
| `mount` | the JWT auth mount, `jwt-github-apps` by default |
| `address` | OpenBao, `https://openbao.skate-forel.ts.net` by default |

Output: `variables`, the values in the dotenv form `docker-swarm-deployment-action`
reads: `NAME=value`, or a heredoc (`NAME<<EOF_…`) for a multi-line value such
as a PEM key, which arrives byte for byte, line endings included. Every value
is masked, a multi-line one line by line.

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
