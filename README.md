# vimanam-action

Run [vimanam](https://github.com/noemaforge/vimanam) in GitHub Actions to:

- **gate pull requests on breaking API changes** for OpenAPI, Protobuf and GraphQL (`mode: breaking-check`), or
- **generate Markdown docs** from a spec, and fail CI when they drift (`mode: docs`, the default).

No Rust toolchain is needed. The action downloads the matching prebuilt vimanam release,
verifies it, and runs it.

## Pin it

**Pin the action to a full commit SHA, not a tag.** A tag such as `@v2` can be moved to other code at
any time. A commit SHA is immutable and always resolves to the code you reviewed.

```yaml
- uses: noemaforge/vimanam-action@db642c608debb2121f7d44fa6e7fcf46546fd9fc # v2
```

Keep the `# v2` comment so the version stays readable. Dependabot and Renovate both bump SHA pins.

## Gate pull requests on breaking changes

The check compares the spec at the pull request's base with `HEAD`, using
`vimanam diff --from-ref <base> --to-ref HEAD`. It needs the base commit in the local history, so
check out with `fetch-depth: 0`. See [how the base is chosen](#how-the-base-is-chosen).

```yaml
name: API compatibility gate

on:
  pull_request:
    paths:
      - "api/**"
      - "proto/**"

permissions:
  contents: read
  pull-requests: write # only needed for comment: true

jobs:
  breaking-check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0

      - name: Check for breaking API changes
        id: vimanam
        uses: noemaforge/vimanam-action@db642c608debb2121f7d44fa6e7fcf46546fd9fc # v2
        with:
          mode: breaking-check
          spec: api/openapi.yaml
          report: true
          comment: true

      - name: Keep the reports
        if: always() && steps.vimanam.outputs.json-report != ''
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: vimanam-reports
          path: |
            ${{ steps.vimanam.outputs.json-report }}
            ${{ steps.vimanam.outputs.markdown-report }}
```

The step fails (exit `3`) when a breaking change is found, after the reports are written. The
Markdown report goes to the job summary, and to one pull request comment that is updated on each push
when `comment: true`.

### How the base is chosen

`base-ref` always wins. Without it, the base depends on the event and on what is checked out:

| Event | Checked out | Base |
| --- | --- | --- |
| `pull_request` (and review events) | the test merge commit (the default of `actions/checkout`) | its first parent, `HEAD^1`: the base branch that the pull request is merged into (if the target branch was just changed, this is still the previous target until GitHub updates the test merge) |
| `pull_request` (and review events) | the pull request's head, or anything else | the merge base of `HEAD` and the base branch |
| `pull_request_target` | the base branch (the default of `actions/checkout`) | none: the step fails, because the pull request is not checked out |
| `pull_request_target` | the pull request | as for `pull_request`. Read [the warning](#limitations) first |
| `merge_group` | any | the event's `base_sha` |
| `push` | any | the event's `before`. The check is skipped when the push creates a branch |
| others | any | none: set `base-ref` |

If the pull request is already merged:

- When `HEAD` is the merge commit on the base branch (or in a `closed` event, the commit of a one-commit pull
  request that was squashed or rebased), the base is `HEAD^1`, the base branch right before that merge.
- When `HEAD` is the pull request's head and it was merged with a merge commit, the base is the merge base of
  `HEAD` and the base branch as it was before that merge (assuming it was merged directly into the base branch,
  not into another branch that later became the base branch). When it was squashed or rebased, `HEAD` is not on
  the base branch, so the normal merge base with the base branch applies.
- When `HEAD` is on the base branch after a multi-commit squash or rebase, or at a later commit on the base
  branch, the step fails and asks for `base-ref`.

The log names the base and the reason, for example
`Base revision: 2f1bd08… (HEAD is the test merge commit of pull request #7; …)`.

The base is not simply `github.event.pull_request.base.sha`. That commit can be older than the base
branch in the checkout, and changes that others already merged would then look like part of the pull request.

The commit that the examples on this page pin does not have these rules yet: it always compares a pull
request with `base.sha`. With that commit, set `base-ref: HEAD^1` and keep the default checkout with
`fetch-depth: 0`.

**Checkout depth.** Use `fetch-depth: 0`. With less history:

- For a test merge commit, the action fetches the missing parent commits itself. This also works with the
  default depth of 1. If the pull request renames the spec in several steps, use `fetch-depth: 0`.
- For anything else on a pull request, the clone must go back far enough to be sure of the merge base, and in
  a shallow clone must share a commit with `base.sha` (a shallow checkout of the pull request alone will not
  have `base.sha` once the base branch has moved past the fork point, so the step fails and asks for
  `fetch-depth: 0`).
- For `push` and `merge_group`, the base commit must be in the clone.

After the step, the clone shows the same history and the same branches as before.

**Access to the base branch.** When the test merge commit is not checked out, the action asks the base
repository for the current base branch. It does not trust `origin/<branch>` in the clone, which can be old in
a reused workspace. This uses the credentials that `actions/checkout` keeps by default. If the base
repository cannot be read, the action prints a warning and uses the base branch from the checkout, but only
if the same fetch also brought `HEAD` (do not combine separate fetches with `git fetch --append`, and avoid custom SSH host aliases other than `ssh.github.com` that do not match `GITHUB_SERVER_URL`). In a private repository with `persist-credentials: false`:

- The test merge commit needs `fetch-depth: 0`.
- A branch of the same repository, or `ref: refs/pull/<number>/head`, needs `fetch-depth: 0`.
- A checkout of a fork needs `base-ref`. So does the head commit of a fork's pull request when it is checked
  out by its SHA; `ref: refs/pull/<number>/head` avoids that.

**When the step fails.** The action does not guess. Besides the cases above, the step fails and asks for
`base-ref` when `HEAD` and the base branch have more than one merge base (criss-cross merges) or none. It
prints a warning when `HEAD` does not contain the pull request's head commit.

### Formats

`format` defaults to `auto`, which picks the format from the file extension:

| Spec | Detected as |
| --- | --- |
| `.json`, `.yaml`, `.yml` | `openapi` (set `format: graphql` for an introspection JSON result) |
| `.graphql`, `.graphqls` | `graphql` |
| `.proto`, `.pb`, `.bin`, `.binpb`, `.fds`, `.protoset`, `.desc`, `.descriptor` | `protobuf` |

```yaml
- uses: noemaforge/vimanam-action@db642c608debb2121f7d44fa6e7fcf46546fd9fc # v2
  with:
    mode: breaking-check
    spec: proto/service.proto
    proto-path: proto          # import roots, one per line
    breaking: wire             # gate on wire changes only (protobuf)
```

Protobuf and GraphQL pass through the same report and gate. OpenAPI-only inputs
(`exclude-extension`, `include-extensions`, `exact-paths`) are rejected with a clear error for other
formats, before any output is written.

### Changes that are not failures

Only `breaking` changes fail the gate. `non_breaking` and `review` changes are reported and never fail
it. `breaking: wire` (protobuf) narrows the gate to wire-level changes, and `fail-on-breaking: false` turns
the gate into a warning.

### Excluding internal operations (OpenAPI)

```yaml
- uses: noemaforge/vimanam-action@db642c608debb2121f7d44fa6e7fcf46546fd9fc # v2
  with:
    mode: breaking-check
    spec: api/openapi.yaml
    exclude-extension: |
      x-internal=true
```

A visibility flip (for example `x-internal` set to `true`) then shows up as an operation removed,
which is what a changelog consumer expects.

## Keep docs in sync (staleness gate)

vimanam's output is deterministic, so CI can fail whenever committed docs drift from the spec.
See [`examples/docs-staleness-gate.yml`](examples/docs-staleness-gate.yml).

```yaml
- uses: noemaforge/vimanam-action@db642c608debb2121f7d44fa6e7fcf46546fd9fc # v2
  with:
    mode: docs
    spec: openapi.json
    output: docs/api-map.md
    detail: summary
    version: v2.5.0
- name: Fail if docs are stale
  run: git diff --exit-code -- docs/api-map.md
```

## Verification of the vimanam binary

The action always verifies the release archive's SHA-256 checksum. For releases that publish
GitHub build-provenance attestations (`v2.5.0` and later), it also runs
`gh attestation verify`, pinned to the release workflow and the release tag. The attestation is
required for those versions, and a failed attestation fails the step. A checksum alone cannot prove
who built the archive, because anyone who can replace an archive can replace its checksum too.

| `version` | `verify-attestation` | Verified |
| --- | --- | --- |
| `v2.5.0` or later | `true` (default) | checksum and attestation |
| before `v2.5.0` | `true` | checksum only (a warning is printed) |
| any | `false` | checksum only (a warning is printed) |

After install, the action checks that the binary reports the version it was asked for.

## Inputs

| Input | Mode | Default | Description |
| --- | --- | --- | --- |
| `mode` | | `docs` | `docs` or `breaking-check` |
| `spec` | both | — | `docs`: path to the spec. `breaking-check`: repository-relative path at `HEAD` (renames are followed back to the base) |
| `working-directory` | both | `.` | Where vimanam runs. In `breaking-check` it selects the Git repository; `spec` and `proto-path` are relative to that repository's root |
| `format` | breaking-check | `auto` | `auto`, `openapi`, `protobuf` or `graphql`. An explicit format must match the file extension |
| `base-ref` | breaking-check | [depends on the event](#how-the-base-is-chosen) | Base revision (commit, branch or tag). Always wins when set. Needs history: `fetch-depth: 0` |
| `contract` | breaking-check | `2` | JSON contract version (`1` is OpenAPI-only) |
| `breaking` | breaking-check | `all` | Protobuf gate scope: `all`, `wire` or `source` |
| `omit-surfaces` | breaking-check | `true` | Leave the full contract surfaces out of the JSON report (contract 2) |
| `exact-paths` | breaking-check | `false` | OpenAPI: report a moved operation as removed plus added |
| `exclude-extension` | breaking-check | — | OpenAPI: `KEY=VALUE` per line, operations to drop before diffing |
| `include-extensions` | breaking-check | — | OpenAPI JSON: comma-separated `x-*` names to attach to report entries |
| `report` | breaking-check | `false` | Append the spec hygiene Deltas section |
| `fail-on-breaking` | breaking-check | `true` | Fail the step on breaking changes |
| `comment` | breaking-check | `false` | Post or update one pull request comment (needs `pull-requests: write`) |
| `extra-args` | both | — | Extra vimanam arguments, one per line, passed through unchanged |
| `proto-path` | docs, breaking-check | — | Protobuf import root (`-I`), one per line (`docs`: relative to `working-directory`) |
| `output` | docs | stdout | Output Markdown file path |
| `detail` | docs | vimanam default | `summary`, `basic`, `standard` or `full` |
| `group-by` | docs | vimanam default | `service`, `method` or `path` |
| `args` | docs | — | Deprecated. Whitespace-split arguments, no quoting. Use `extra-args` |
| `version` | both | `v2.5.0` | Exact vimanam release tag |
| `verify-attestation` | both | `true` | See [Verification](#verification-of-the-vimanam-binary) |
| `token` | both | `${{ github.token }}` | Token for downloads, attestation checks and the pull request comment |

In `breaking-check`, `extra-args` may not set flags the action manages (`--format`, `-o`, `--output`, `--from-ref`,
`--to-ref`, `--spec`, `--from-spec`, `--to-spec`, `--fail-on-breaking`, `--contract`, `--breaking`,
`--omit-surfaces`, `--exact-paths`, `--report`, `--exclude-extension`, `--include-extensions`, `-I`,
`--proto-path`, `--old-proto-path`, `--new-proto-path`). Use the dedicated input instead.
The Markdown-only flags `--context` (GraphQL), `--max-tokens`, `--token-estimator` and
`--chars-per-token` go to the Markdown report only, because the JSON report rejects them.

## Outputs

Set by `mode: breaking-check`; empty in `docs` mode, and empty when the check is skipped because the
base revision is all zeros (a new branch). Guard uploads on `json-report != ''` for that case.

| Output | Description |
| --- | --- |
| `breaking` | Number of breaking changes |
| `non_breaking` | Number of non-breaking changes |
| `review` | Number of changes that need review |
| `json-report` | Path of the JSON report |
| `markdown-report` | Path of the Markdown report |

## Migrating from v1

- The default `mode` is `docs`, so existing workflows keep generating Markdown.
- The default `version` is now `v2.5.0` (it was `v0.6.0`). Output can differ between vimanam
  releases; pin `version` if you need the old output byte for byte.
- `args` still works, but `extra-args` is the replacement: one argument per line, no word splitting,
  no globbing.
- Pin to the new commit SHA and the `# v2` comment.

## Supported runners

| OS | Arch |     |
| --- | --- | --- |
| Linux | x86_64, aarch64 | ✓ |
| macOS | Intel, Apple Silicon | ✓ |
| Windows | x86_64 | docs mode only |

`mode: breaking-check` runs on Linux and macOS runners and fails with a clear message on Windows.
Other combinations (for example Windows ARM) have no prebuilt binary, and the action fails with a clear message.

## Limitations

- `breaking-check` compares Git revisions. It does not compare two directories or files on disk.
- `comment: true` only works on `pull_request` events. On a fork's pull request the token is read-only, so
  the comment is skipped with a warning and the gate still applies.
- `breaking-check` needs the pull request to be checked out. `pull_request_target` checks out the base
  branch, so use `pull_request`.
- **Do not check out a pull request in a `pull_request_target` workflow unless you must.** That workflow has
  the base repository's secrets and often a token that can write, while the files come from anyone who can
  open a pull request. No step may run or trust those files: no builds, no scripts, no local actions. Set
  `persist-credentials: false` and the smallest `permissions`. If you only want the comment on pull requests
  from forks, run the check on `pull_request` and post its report from a separate `workflow_run` workflow.
- `breaking-check` only uses the repository that contains the checkout. It fails if `working-directory` is
  inside a directory that itself has the layout of a Git repository, such as a bare one.
- In a container job, Git can refuse a repository that another user owns. Add it to `safe.directory` in an
  earlier step.
- On a push that creates a branch (the base is all zeros), the check is skipped with a notice.

## Pinning other actions

The examples pin `actions/checkout` and `actions/upload-artifact` to the commit of their latest release
tag, with the version in a trailing comment. Update them with Dependabot or Renovate, as for this action.

## License

[Apache-2.0](LICENSE)
