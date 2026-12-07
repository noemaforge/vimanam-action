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
check out with `fetch-depth: 0`.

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
| `base-ref` | breaking-check | pull request base SHA, or the push event's `before` | Base revision (commit, branch or tag). Needs history: `fetch-depth: 0` |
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

In `breaking-check`, `extra-args` may not set flags the action manages (`--format`, `-o`, `--from-ref`,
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
- On a push that creates a branch (the base is all zeros), the check is skipped with a notice.

## Pinning other actions

The examples pin `actions/checkout` and `actions/upload-artifact` to the commit of their latest release
tag, with the version in a trailing comment. Update them with Dependabot or Renovate, as for this action.

## License

[Apache-2.0](LICENSE)
