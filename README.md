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
  - id: openbao
    uses: matchory/openbao-secrets-action@<sha>
    with:
      secrets: |
        personal-data-hash-key key    PERSONAL_DATA_HASH_KEY
        personal-data-hash-key key_id PERSONAL_DATA_HASH_KEY_ID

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
| `secrets` | one value per line: `<entry> <field> <NAME>`, the KV v2 entry under `secret/<environment>/apps/<repository_id>/`, the field, and the name it is returned under. `#` starts a comment |
| `role` | `app-secrets` by default |
| `mount` | the JWT auth mount, `jwt-github-apps` by default |
| `address` | OpenBao, `https://openbao.skate-forel.ts.net` by default |

Output: `variables`, the values as `NAME=value` lines, each masked.

The job's runner needs a tailnet grant to `svc:openbao:443`. A missing entry or
field stops the step. So does a multi-line value, since GitHub masks only a
value's first line; store such a value base64-encoded. Run the action after
the third-party steps that don't need the values, and pass its output only to
the step that does.

## Test

```sh
test/secrets_test.sh
```
