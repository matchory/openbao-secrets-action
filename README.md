# OpenBao secrets action

Reads secrets from [OpenBao](https://openbao.org)'s KV v2 store into a GitHub
Actions job, logged in with the job's own GitHub OIDC token. Nothing has to be
stored in GitHub: no OpenBao token, no AppRole secret, no copies of the values.

```yaml
- id: bao
  uses: matchory/openbao-secrets-action@<sha> # v2.0.0
  with:
    role: my-apps
    path: apps/{repository_id}/{environment}
    env-file: true
```

## How it works

1. The action asks GitHub for an OIDC token for the job, with the audience
   `openbao` (the `audience` input).
2. It logs in to OpenBao's JWT auth method (`mount`) as `role` with that token.
   OpenBao checks the token's signature and claims against the role, and
   issues a short-lived OpenBao token with the role's policies.
3. It fills each `{key}` in `path` from the login's metadata: the claims the
   role copies there with `claim_mappings`, such as `repository_id` and
   `environment`.
4. It reads the entries you list under that path, or every entry directly
   under it, and returns the values as dotenv lines (`variables`) and, if you
   ask, as a file a script step sources (`env-file`).
5. It revokes its OpenBao token when the step ends, whether the step
   succeeded or failed.

Every value is masked in the job's log before it's written anywhere. The step
summary lists each variable with the entry, field and KV version it came
from, so a run shows which version it got, but never a value.

## Compared to hashicorp/vault-action

[`hashicorp/vault-action`](https://github.com/hashicorp/vault-action) also
works with OpenBao, and does more: other auth methods, other secrets
engines, Windows runners. This action does less, more safely by default:

- Values never go into `$GITHUB_ENV`, where every later step would get them;
  `vault-action` puts them there unless you set `exportEnv: false`.
- Its OpenBao token is revoked when the step ends, not left until its TTL.
- It is one short shell script that calls no other actions, not a bundled
  Node application.
- The path can come from the login (`apps/{repository_id}/{environment}`),
  and it can read every entry under it without naming each one.

## Usage

The job needs `id-token: write` to get an OIDC token, and network access to
OpenBao.

### In a script step

With `env-file: true`, the action writes the values to a file that only the
job's user can read, as `export NAME='value'` lines. A script step sources
it:

```yaml
jobs:
  release:
    runs-on: ubuntu-latest
    environment: production
    permissions:
      contents: read
      id-token: write
    env:
      BAO_ADDR: ${{ vars.BAO_ADDR }}
    steps:
      - id: bao
        uses: matchory/openbao-secrets-action@<sha> # v2.0.0
        with:
          role: my-apps
          path: apps/{repository_id}/{environment}
          env-file: true

      - run: |
          set -a
          # shellcheck source=/dev/null
          . "$ENV_FILE"
          set +a
          rm "$ENV_FILE"
          ./publish
        env:
          ENV_FILE: ${{ steps.bao.outputs.env-file }}
```

The `shellcheck` directive keeps actionlint from following a path that is only
known at run time. Removing the file in the last step that needs it keeps it
from later steps (see [Security model](#security-model)).

### Choosing values and names

With `secrets` empty, the action returns every entry directly under `path`.
An entry's field `value` comes back under the entry's name, any other field
as `<ENTRY>_<FIELD>`, upper-cased, with `-` and `.` as `_`:

| Entry | Fields | Variables |
|---|---|---|
| `api-key` | `value` | `API_KEY` |
| `signing-key` | `key`, `key_id` | `SIGNING_KEY_KEY`, `SIGNING_KEY_KEY_ID` |

To read only some fields, or to choose their names, list one per line as
`<entry> <field> <NAME>`. `#` starts a comment:

```yaml
    with:
      role: my-apps
      path: apps/{repository_id}/{environment}
      secrets: |
        # entry      field   variable
        api-key      value   API_TOKEN
        signing-key  key     SIGNING_KEY
```

### Inputs

| Input | Default | |
|---|---|---|
| `role` | required | The JWT auth role the job logs in as. |
| `path` | required | The path the entries are under, below `kv-mount`. Each `{key}` is replaced with that key from the login's metadata, and must come out as one path segment. A path without placeholders is used as is. |
| `secrets` | empty | The entries to read, one per line as `<entry> <field> <NAME>`. Empty: every entry directly under `path`, named as described above. |
| `address` | `$BAO_ADDR` | OpenBao's address, such as `https://openbao.example.com`. Set `BAO_ADDR` once for the workflow (or from an organization variable, `${{ vars.BAO_ADDR }}`) instead of in every step. |
| `mount` | `jwt` | The path of the JWT auth method the role is on. |
| `kv-mount` | `secret` | The path of the KV v2 secrets engine. |
| `audience` | `openbao` | The audience of the GitHub OIDC token. The role's `bound_audiences` must include it. |
| `env-file` | `false` | `true`: also write the values to a file and return its path as `env-file`. |

### Outputs

| Output | |
|---|---|
| `variables` | The values as dotenv lines, `NAME=value`. A multi-line value, such as a PEM key, comes as a heredoc, `NAME<<EOF_<random>`, the form `$GITHUB_ENV` uses, byte for byte, trailing newlines included. For an action input that takes that form. |
| `env-file` | With `env-file: true`, the path of the file of `export NAME='value'` lines. Any POSIX shell reads the values back byte for byte. |

### Errors

The step fails, after revoking its token, when:

- `role`, `path` or the address is empty, or `path`, an entry or a variable
  name isn't valid (checked before logging in),
- a `{key}` in `path` is missing from the login's metadata, or isn't a single
  path segment, such as `..` or a value with a `/`,
- a listed entry or field doesn't exist, or the entry's current version is
  deleted,
- OpenBao refuses a read (the error shows the HTTP status),
- two values would get the same variable name, or
- `secrets` is empty and there is nothing under `path`.

Reading every entry, the action skips one whose current version is deleted,
with a warning, so deleting an entry doesn't break every run.

## Setting up OpenBao

The action needs a JWT auth method that trusts GitHub, a role for your jobs,
and a policy that lets that role read its path. The setup below gives each
repository and environment its own path, `apps/<repository_id>/<environment>`,
that no other repository's job can read, with one role and one policy for all
of them.

### 1. The JWT auth method

```sh
bao auth enable jwt
bao write auth/jwt/config \
  oidc_discovery_url=https://token.actions.githubusercontent.com \
  bound_issuer=https://token.actions.githubusercontent.com
```

Give the method its own mount (`bao auth enable -path=github-actions jwt`,
then `mount: github-actions`) if other roles share `jwt` without these
`claim_mappings`: their logins would overwrite the alias metadata the policy
below depends on.

### 2. The policy

A templated policy reads the path from the metadata of the identity the job
logged in as. Use the accessor of the auth method from step 1:

```sh
accessor=$(bao auth list -format=json | jq -r '."jwt/".accessor')
prefix="{{identity.entity.aliases.$accessor.metadata.repository_id}}/{{identity.entity.aliases.$accessor.metadata.environment}}"

bao policy write my-apps - <<EOF
path "secret/data/apps/$prefix/*" {
  capabilities = ["read"]
}
# Only needed to read every entry when secrets is empty.
path "secret/metadata/apps/$prefix/" {
  capabilities = ["list"]
}
EOF
```

The policy, not the action, decides what a job may read. The action's `path`
only has to match it.

### 3. The role

```sh
bao write auth/jwt/role/my-apps - <<'EOF'
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["openbao"],
  "bound_claims": {
    "repository_owner_id": "<your organization's ID>",
    "environment": ["staging", "production"]
  },
  "claim_mappings": {
    "repository_id": "repository_id",
    "environment": "environment"
  },
  "token_policies": ["my-apps"],
  "token_ttl": "10m"
}
EOF
```

- **`user_claim: sub`** makes one identity per repository and environment
  (`repo:<owner>/<repo>:environment:<name>`). Every login writes the
  `claim_mappings` into that identity's metadata, so jobs of different
  environments never overwrite each other's.
- **`bound_claims`** decides which jobs may log in at all. Bind IDs, not
  names (`repository_owner_id`, `repository_id`): a name can be given up and
  claimed by someone else. Binding `environment` limits the role to jobs that
  run in one, so GitHub's environment protection rules (required reviewers,
  deployment branches) apply before any secret is read. Get your
  organization's ID with `gh api orgs/<org> --jq .id`.
- **`repository_id`** in the path, not the repository's name, means a
  renamed or transferred repository can't reach another one's secrets.
- **`token_ttl`** only needs to cover the step: the action revokes its token
  when the step ends, and the TTL caps a token that somehow isn't.

### 4. The secrets

```sh
bao kv put -mount=secret apps/<repository_id>/production/api-key value=…
bao kv put -mount=secret apps/<repository_id>/production/signing-key key=@key.pem key_id=2026-1
```

Get a repository's ID with `gh api repos/<owner>/<repo> --jq .id`.

## Security model

What the action does:

- **No secret on a command line.** The GitHub and OpenBao tokens travel in
  headers read from file descriptors, and values through stdin and the
  environment, so neither shows up in the runner's process list.
- **Masked before written.** Every value is registered with the runner's
  masking before it is written to an output or a file. A multi-line value is
  masked line by line, since masking works per line.
- **Checked before logging in.** `path`, entries, fields and variable names
  are checked against strict patterns, so no input or metadata value can step
  out of the path with `..` or a `/`.
- **Revoked on exit.** The OpenBao token is revoked when the step ends,
  successfully or not.
- **No `$GITHUB_ENV`.** Values never go into every later step's environment.

What it can't do, and how to limit it:

- **Every later step in the job can read the values.** Steps of one job run
  as the same user, so a later step, third-party actions included, can read
  `variables` (through `steps.<id>.outputs`) and the `env-file`. Run this
  action after the third-party steps that don't need the values, pass them
  only to the step that does, and remove the env file when you're done with
  it. Use a separate job for anything you don't trust with the secrets.
- **Masking isn't encryption.** It hides exact matches in the log. A step
  that prints a value transformed (base64, URL-encoded, a substring) shows it.
- **The policy is the boundary.** Whatever the role's policy allows, any job
  that can log in as the role can read, whatever `path` it passes. Keep
  `bound_claims` and the policy as narrow as the setup above.
- **Runners you don't control.** On a self-hosted runner, anyone with access
  to the machine during the job can read the env file in the runner's temp
  directory.

## Runner requirements

Linux or macOS runners with `bash` 4 or later, `curl`, `jq` and `openssl` on
the `PATH`. GitHub's Ubuntu runners have them all. macOS's own `/bin/bash` is
3.2, so a macOS runner needs a newer `bash` first on the `PATH`. Windows
runners aren't supported.

## Verifying a release

Every release is [immutable](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases):
its tag can't be moved or deleted, and GitHub signs an attestation that binds
the tag to its commit. Commits to `main` are signed, and reach it only
through a reviewed pull request.

Pin a release by its commit SHA, with the tag as a comment so Dependabot or
Renovate can propose updates:

```yaml
uses: matchory/openbao-secrets-action@<sha> # v2.0.0
```

Before you pin a SHA, check that it's the release's:

```sh
gh release verify v2.0.0 --repo matchory/openbao-secrets-action
```

This prints the commit the tag resolves to, and fails if the attestation is
missing or doesn't match. The action is a single shell script,
[`secrets.sh`](secrets.sh), and calls no other actions, so the pinned commit
is all the code that runs.

## Versioning

Releases follow [semantic versioning](https://semver.org). A change that
breaks an existing workflow's inputs, outputs, variable names or OpenBao
setup is a new major version.

## Development

```sh
test/secrets_test.sh                      # runs secrets.sh against a stub curl
shellcheck secrets.sh test/secrets_test.sh
```

## Security

Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
