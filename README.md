# vimanam-action

Run [vimanam](https://github.com/noemaforge/vimanam) in GitHub Actions to generate Markdown
documentation from an OpenAPI/Swagger JSON spec — **no Rust toolchain required**. The action
downloads the matching prebuilt release binary, verifies its SHA256 checksum, and runs it.

## Usage

```yaml
- uses: noemaforge/vimanam-action@v1
  with:
    spec: openapi.json
    output: docs/api.md
    detail: full
```

## Keep docs in sync (staleness gate)

vimanam's output is deterministic, so you can fail CI whenever the committed docs drift from
the spec:

```yaml
- uses: noemaforge/vimanam-action@v1
  with:
    spec: openapi.json
    output: docs/api-map.md
    detail: summary
- name: Fail if docs are stale
  run: git diff --exit-code -- docs/api-map.md
    || { echo "::error::docs/api-map.md is out of date — regenerate and commit"; exit 1; }
```

See [`examples/`](examples/) for complete workflows.

## Inputs

| Input      | Required | Default          | Description |
| ---------- | -------- | ---------------- | ----------- |
| `spec`     | yes      | —                | Path to the OpenAPI/Swagger JSON spec |
| `output`   | no       | stdout           | Output Markdown file path |
| `detail`   | no       | vimanam default  | `summary` \| `basic` \| `standard` \| `full` |
| `group-by` | no       | vimanam default  | `service` \| `method` \| `path` |
| `args`     | no       | —                | Extra raw CLI args appended verbatim (e.g. `--service-filter Auth --include-auth`) |
| `version`  | no       | `v0.6.0`         | vimanam release tag to install |
| `token`    | no       | `${{ github.token }}` | Token used to download release assets |

## Supported runners

| OS      | Arch                  |     |
| ------- | --------------------- | --- |
| Linux   | x86_64, aarch64       | ✓   |
| macOS   | Intel, Apple Silicon  | ✓   |
| Windows | x86_64                | ✓   |

Other combinations (e.g. Windows ARM) have no prebuilt binary; the action fails with a clear message.

## License

[Apache-2.0](LICENSE)
