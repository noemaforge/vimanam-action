#!/usr/bin/env bash
# `breaking-check` mode: compare the spec at BASE_REF with HEAD using
# `vimanam diff --from-ref/--to-ref`, write JSON and Markdown reports, publish
# them, and fail the step on breaking changes (exit 3) unless told not to.
#
# Paths (SPEC, PROTO_PATH) are repository-relative to the repository that
# contains the working directory. BASE_REF must be present in local history. When
# it is empty, base-ref.sh chooses the base from the event (its inputs are listed
# there).
# Outputs are empty when the check is skipped (a base revision of all zeros).
#
# Inputs (environment): SPEC, BASE_REF, FORMAT, PROTO_PATH, CONTRACT, BREAKING,
# OMIT_SURFACES, EXACT_PATHS, EXCLUDE_EXTENSION, INCLUDE_EXTENSIONS, REPORT,
# FAIL_ON_BREAKING, COMMENT, PR_NUMBER, EXTRA_ARGS, GH_TOKEN, GITHUB_*,
# RUNNER_TEMP (optional).
set -euo pipefail

readonly COMMENT_LIMIT=60000
readonly SUMMARY_LIMIT=900000

# Neutralize control characters and `##[name]` runner commands, which GitHub
# Actions obeys mid-line.
safe_log() {
  local LC_ALL=C text="$1"
  if [[ "${text}" == *[[:cntrl:]]* ]]; then
    text="$(printf '%s' "${text}" | LC_ALL=C tr '[:cntrl:]' '?')"
  fi
  while [[ "${text}" == *"##["* ]]; do
    text="${text%%"##["*}## [${text#*"##["}"
  done
  printf '%s' "${text}"
}

fail() {
  echo "::error::$(safe_log "$*")"
  exit 1
}

check_bool() {
  case "$2" in
    true | false) ;;
    *) fail "$1 must be 'true' or 'false' (got '$2')" ;;
  esac
}

# True when the value has any non-whitespace content (multi-line inputs).
has_content() {
  [ -n "$(printf '%s' "$1" | tr -d '[:space:]')" ]
}

has_control_chars() {
  local LC_ALL=C
  case "$1" in
    *[[:cntrl:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

# protobuf | graphql | other (.json, .yaml, .yml and anything else)
extension_kind() {
  local lower
  lower="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  case "${lower}" in
    *.proto | *.pb | *.bin | *.binpb | *.fds | *.protoset | *.desc | *.descriptor) echo protobuf ;;
    *.graphql | *.graphqls) echo graphql ;;
    *) echo other ;;
  esac
}

detect_format() {
  case "$(extension_kind "$1")" in
    protobuf) echo protobuf ;;
    graphql) echo graphql ;;
    *) echo openapi ;;
  esac
}

# --- Git --------------------------------------------------------------------------

# Only `gh` needs the token, so Git and vimanam run without it.
TOKEN="${GH_TOKEN:-}"
unset GH_TOKEN

# Only use the repository that contains the checkout. Git also accepts a plain
# directory with the layout of a repository, and a checkout can contain one. Turn
# that off for every Git process, vimanam's included, after any setting that the
# workflow made in the same way.
git_settings="${GIT_CONFIG_COUNT:-0}"
[[ "${git_settings}" =~ ^[0-9]{1,6}$ ]] || fail "GIT_CONFIG_COUNT is not a number"
git_settings="$((10#${git_settings}))"
export "GIT_CONFIG_KEY_${git_settings}=safe.bareRepository"
export "GIT_CONFIG_VALUE_${git_settings}=explicit"
export GIT_CONFIG_COUNT="$((git_settings + 1))"

repo_checked=false
require_repository() {
  [ "${repo_checked}" != "true" ] || return 0
  local common_dir cwd dir git_dir prefix problem
  cwd="$(pwd && echo x)" || fail "could not read the working directory"
  cwd="${cwd%$'\n'x}"
  dir="$(pwd -P && echo x)" || fail "could not read the working directory"
  dir="${dir%$'\n'x}"
  if has_control_chars "${dir}" || has_control_chars "${cwd}"; then
    fail "working-directory path contains a control character"
  fi
  # Git before 2.38 does not know the setting, so look for such a directory as well.
  while [ ! -e "${dir%/}/.git" ]; do
    prefix="${dir%/}"
    if { [ -e "${prefix}/HEAD" ] || [ -L "${prefix}/HEAD" ]; } &&
      { [ -e "${prefix}/commondir" ] || [ -L "${prefix}/commondir" ] ||
        { { [ -e "${prefix}/objects" ] || [ -L "${prefix}/objects" ]; } &&
          { [ -e "${prefix}/refs" ] || [ -L "${prefix}/refs" ]; }; }; }; then
      fail "working-directory is inside a directory with the layout of a Git repository (${dir}). Use a directory of a normal checkout."
    fi
    [ "${dir}" != "/" ] || break
    dir="${dir%/*}"
    dir="${dir:-/}"
  done
  if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
    problem="$(LC_ALL=C git rev-parse --is-inside-work-tree 2>&1 || true)"
    case "${problem}" in
      *"dubious ownership"* | *"owned by someone else"*)
        fail "Git does not use this repository because another user owns it, which is common in container jobs. Run this in an earlier step: git config --global --add safe.directory \"\$(pwd)\" (in the repository's root)"
        ;;
    esac
    fail "not inside a Git repository (working directory: ${cwd})"
  fi
  git_dir="$(git rev-parse --git-dir && echo x)" || fail "could not read the repository path"
  git_dir="${git_dir%$'\n'x}"
  common_dir="$(git rev-parse --git-common-dir && echo x)" || fail "could not read the repository path"
  common_dir="${common_dir%$'\n'x}"
  if has_control_chars "${git_dir}" || has_control_chars "${common_dir}"; then
    fail "repository path contains a control character"
  fi
  repo_checked=true
}

# Finding the base of a pull request can fetch. That changes which commits a shallow
# clone shows, for every branch in it. Later steps must find the clone as it was.
state_dir=""
state_paths=()
report_dir=""
outputs_written=false
save_state() {
  local name path tmp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  if has_control_chars "${tmp_root}"; then
    fail "temporary directory path contains a control character"
  fi
  state_dir="$(mktemp -d "${tmp_root}/vimanam-git-state.XXXXXX")"
  for name in shallow FETCH_HEAD; do
    path="$(git rev-parse --git-path "${name}" && echo x)" || fail "could not read the repository path"
    path="${path%$'\n'x}"
    if has_control_chars "${path}"; then
      fail "repository path contains a control character"
    fi
    if [ -e "${path}" ]; then cp -p "${path}" "${state_dir}/${name}"; fi
    state_paths+=("${path}")
  done
}
restore_state() {
  local path saved
  for path in ${state_paths[@]+"${state_paths[@]}"}; do
    saved="${state_dir}/$(basename "${path}")"
    if [ ! -e "${saved}" ]; then
      rm -f "${path}" ||
        echo "::warning::Could not restore $(safe_log "${path}"); the clone may show different history than before."
    elif ! cmp -s "${saved}" "${path}"; then
      { cp -p "${saved}" "${path}.vimanam" && mv -f "${path}.vimanam" "${path}"; } || {
        rm -f "${path}.vimanam" 2>/dev/null || true
        echo "::warning::Could not restore $(safe_log "${path}"); the clone may show different history than before."
      }
    fi
  done
  rm -rf "${state_dir}"
}
cleanup() {
  if [ -n "${state_dir}" ]; then
    restore_state
  fi
  if [ "${outputs_written}" != "true" ] && [ -n "${report_dir}" ]; then
    rm -rf "${report_dir}"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Windows runners get docs mode only (see README). Refuse before any output.
if [ "${RUNNER_OS:-}" = "Windows" ]; then
  fail "breaking-check is not supported on Windows runners yet. Use mode: docs there, or a Linux or macOS runner."
fi

# Inputs. An empty value (for example from an unset expression) means the default.
SPEC="${SPEC:-}"
BASE_REF="${BASE_REF:-}"
FORMAT="${FORMAT:-auto}"
PROTO_PATH="${PROTO_PATH:-}"
CONTRACT="${CONTRACT:-2}"
BREAKING="${BREAKING:-all}"
OMIT_SURFACES="${OMIT_SURFACES:-true}"
EXACT_PATHS="${EXACT_PATHS:-false}"
EXCLUDE_EXTENSION="${EXCLUDE_EXTENSION:-}"
INCLUDE_EXTENSIONS="${INCLUDE_EXTENSIONS:-}"
REPORT="${REPORT:-false}"
FAIL_ON_BREAKING="${FAIL_ON_BREAKING:-true}"
COMMENT="${COMMENT:-false}"
PR_NUMBER="${PR_NUMBER:-}"
EXTRA_ARGS="${EXTRA_ARGS:-}"

[ -n "${SPEC}" ] || fail "spec is required"
if has_control_chars "${SPEC}"; then
  fail "spec path contains a control character"
fi
if [ -n "${BASE_REF}" ] && has_control_chars "${BASE_REF}"; then
  fail "base-ref contains a control character"
fi
if [ -n "${PR_NUMBER}" ] && [[ ! "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
  fail "pull_request.number is not a number"
fi
check_bool omit-surfaces "${OMIT_SURFACES}"
check_bool exact-paths "${EXACT_PATHS}"
check_bool report "${REPORT}"
check_bool fail-on-breaking "${FAIL_ON_BREAKING}"
check_bool comment "${COMMENT}"
case "${CONTRACT}" in
  1 | 2) ;;
  *) fail "contract must be 1 or 2 (got '${CONTRACT}')" ;;
esac
case "${BREAKING}" in
  all | wire | source) ;;
  *) fail "breaking must be all, wire or source (got '${BREAKING}')" ;;
esac

# --- Validate the combination before any output is produced ------------------

if [ "${FORMAT}" = "auto" ]; then
  FORMAT="$(detect_format "${SPEC}")"
fi
case "${FORMAT}" in
  openapi | protobuf | graphql) ;;
  *) fail "format must be auto, openapi, protobuf or graphql (got '${FORMAT}')" ;;
esac
# vimanam sniffs the file itself and has no format flag, so an explicit format
# must agree with the extension, or the file would be read as the wrong format.
case "$(extension_kind "${SPEC}"):${FORMAT}" in
  protobuf:protobuf | graphql:graphql | other:openapi | other:graphql) ;; # other:graphql = introspection JSON
  *) fail "format '${FORMAT}' does not match spec '${SPEC}' (use format: auto, or the format for this file)" ;;
esac

if [ "${FORMAT}" != "openapi" ]; then
  if has_content "${EXCLUDE_EXTENSION}" || has_content "${INCLUDE_EXTENSIONS}" || [ "${EXACT_PATHS}" = "true" ]; then
    fail "exclude-extension, include-extensions and exact-paths are OpenAPI-only (format: ${FORMAT})"
  fi
  [ "${CONTRACT}" = "2" ] || fail "contract 1 is OpenAPI-only (format: ${FORMAT})"
fi
if [ "${FORMAT}" != "protobuf" ]; then
  has_content "${PROTO_PATH}" && fail "proto-path applies to protobuf only (format: ${FORMAT})"
  [ "${BREAKING}" = "all" ] || fail "breaking: ${BREAKING} applies to protobuf only (format: ${FORMAT})"
fi

# include-extensions: comma-separated, but YAML block scalars give newlines.
INCLUDE_LIST=""
if has_content "${INCLUDE_EXTENSIONS}"; then
  INCLUDE_LIST="$(printf '%s' "${INCLUDE_EXTENSIONS}" | tr '\r\n\t ' ',,,,' | tr -s ',' | sed -e 's/^,//' -e 's/,$//')"
  if [ "${CONTRACT}" != "2" ]; then
    fail "include-extensions requires contract 2"
  fi
fi

# extra-args: one argument per line. Reserved flags are managed by the action;
# Markdown-only flags go to the Markdown run only (the JSON run rejects them).
extra_common=()
extra_md=()
md_value_pending=false
while IFS= read -r line; do
  line="${line%$'\r'}"
  [ -n "${line//[[:space:]]/}" ] || continue
  if [ "${md_value_pending}" = "true" ]; then
    extra_md+=("${line}")
    md_value_pending=false
    continue
  fi
  case "${line%%=*}" in
    --format | -o | --output | --from-ref | --to-ref | --spec | --from-spec | --to-spec | \
      --fail-on-breaking | --contract | --breaking | --omit-surfaces | --exact-paths | --report | \
      --exclude-extension | --include-extensions | -I | --proto-path | --old-proto-path | --new-proto-path)
      fail "extra-args cannot set ${line%%=*}; it is managed by the action (use its dedicated input)"
      ;;
    --context)
      extra_md+=("${line}")
      ;;
    --max-tokens | --token-estimator | --chars-per-token)
      extra_md+=("${line}")
      if [ "${line}" = "${line%%=*}" ]; then
        md_value_pending=true
      fi
      ;;
    *)
      extra_common+=("${line}")
      ;;
  esac
done <<< "${EXTRA_ARGS}"
if [ "${md_value_pending}" = "true" ]; then
  fail "extra-args: a Markdown-only flag is missing its value on the next line"
fi

# --- Resolve the base revision ------------------------------------------------

base_reason="the base-ref input"
if [ -z "${BASE_REF}" ]; then
  if [ -n "${PR_HEAD_SHA:-}" ]; then
    require_repository
    save_state
  fi
  # Two lines: the commit and the reason. The script reports its own errors.
  chosen="$(bash "$(dirname "${BASH_SOURCE[0]}")/base-ref.sh")" || exit 1
  BASE_REF="${chosen%%$'\n'*}"
  base_reason="${chosen#*$'\n'}"
fi
if [[ "${BASE_REF}" =~ ^0+$ ]]; then
  echo "::notice::The base revision is all zeros (a new branch has no earlier commit); skipping the breaking-change check."
  exit 0
fi
require_repository
if ! git rev-parse --verify --quiet "${BASE_REF}^{commit}" >/dev/null; then
  fail "base revision ${BASE_REF} is not in the local history. Check out with 'fetch-depth: 0' (or fetch the base commit) before this step."
fi
echo "Base revision: $(git rev-parse --verify "${BASE_REF}^{commit}") (${base_reason})"

# --- Build the arguments -----------------------------------------------------

# One directory per invocation, so several specs in one job never overwrite each other.
tmp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
if has_control_chars "${tmp_root}"; then
  fail "temporary directory path contains a control character"
fi
report_dir="$(mktemp -d "${tmp_root}/vimanam-breaking-check.XXXXXX")"
json_out="${report_dir}/report.json"
md_out="${report_dir}/report.md"

common=(diff --from-ref "${BASE_REF}" --to-ref HEAD --spec "${SPEC}" --contract "${CONTRACT}")
if [ "${BREAKING}" != "all" ]; then
  common+=(--breaking "${BREAKING}")
fi
if [ "${EXACT_PATHS}" = "true" ]; then
  common+=(--exact-paths)
fi
if [ "${REPORT}" = "true" ]; then
  common+=(--report)
fi
while IFS= read -r line; do
  line="${line%$'\r'}"
  if [ -n "${line//[[:space:]]/}" ]; then
    common+=(--exclude-extension "${line}")
  fi
done <<< "${EXCLUDE_EXTENSION}"
while IFS= read -r line; do
  line="${line%$'\r'}"
  if [ -n "${line//[[:space:]]/}" ]; then
    common+=(-I "${line}")
  fi
done <<< "${PROTO_PATH}"
common+=(${extra_common[@]+"${extra_common[@]}"})

json_args=("${common[@]}" --format json)
if [ "${CONTRACT}" = "2" ] && [ "${OMIT_SURFACES}" = "true" ]; then
  json_args+=(--omit-surfaces)
fi
if [ -n "${INCLUDE_LIST}" ]; then
  json_args+=(--include-extensions "${INCLUDE_LIST}")
fi

md_args=("${common[@]}" --format markdown)
md_args+=(${extra_md[@]+"${extra_md[@]}"})

# --- Run ------------------------------------------------------------------------

# The JSON run carries the gate: vimanam writes the full report, then exits 3
# on breaking changes (or 1/2 on errors). The status is read, not obeyed.
set +e
vimanam "${json_args[@]}" --fail-on-breaking -o "${json_out}"
gate_status=$?
set -e
case "${gate_status}" in
  0 | 3) ;;
  *) fail "vimanam diff failed (exit ${gate_status})" ;;
esac

vimanam "${md_args[@]}" -o "${md_out}"

PYTHON="$(command -v python3 || command -v python || true)"
[ -n "${PYTHON}" ] || fail "python3 is required to read the JSON summary"
counts="$("${PYTHON}" -c '
import json, sys
summary = json.load(open(sys.argv[1], encoding="utf-8"))["summary"]
print(summary["breaking"], summary["non_breaking"], summary["review"])
' "${json_out}")"
read -r breaking non_breaking review <<< "${counts}"

{
  echo "breaking=${breaking}"
  echo "non_breaking=${non_breaking}"
  echo "review=${review}"
  echo "json-report=${json_out}"
  echo "markdown-report=${md_out}"
} >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
outputs_written=true

echo "vimanam diff: ${breaking} breaking, ${non_breaking} non-breaking, ${review} review"

# --- Publish --------------------------------------------------------------------

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  head -c "${SUMMARY_LIMIT}" "${md_out}" >> "${GITHUB_STEP_SUMMARY}"
  echo "" >> "${GITHUB_STEP_SUMMARY}"
fi

# One comment per spec: the marker carries a checksum of the spec path (HTML
# comments cannot contain "--", so the path itself cannot be used).
spec_key="$(printf '%s' "${SPEC}" | cksum | awk '{print $1}')"
MARKER="<!-- vimanam-breaking-check ${spec_key} -->"

post_comment() {
  if [ -z "${PR_NUMBER}" ]; then
    echo "::notice::comment: true has no effect outside pull_request events; skipping the pull request comment."
    return 0
  fi
  local body="${report_dir}/comment.md" size ids existing
  size="$(wc -c < "${md_out}" | tr -d '[:space:]')" || return 1
  {
    echo "${MARKER}"
    if [ "${size}" -gt "${COMMENT_LIMIT}" ]; then
      head -c "${COMMENT_LIMIT}" "${md_out}"
      printf '\n\n_The report is truncated. See the job summary or the JSON report for the full output._\n'
    else
      cat "${md_out}"
    fi
  } > "${body}" || return 1

  # Explicit checks: errexit does not apply inside a function called from `if !`.
  ids="$(GH_TOKEN="${TOKEN}" gh api --paginate "repos/${GITHUB_REPOSITORY}/issues/${PR_NUMBER}/comments" \
    --jq ".[] | select(.body | contains(\"${MARKER}\")) | .id")" || return 1
  existing="$(printf '%s\n' "${ids}" | head -n 1)"
  if [ -n "${existing}" ]; then
    GH_TOKEN="${TOKEN}" gh api --method PATCH "repos/${GITHUB_REPOSITORY}/issues/comments/${existing}" -F "body=@${body}" >/dev/null || return 1
  else
    GH_TOKEN="${TOKEN}" gh api --method POST "repos/${GITHUB_REPOSITORY}/issues/${PR_NUMBER}/comments" -F "body=@${body}" >/dev/null || return 1
  fi
}

if [ "${COMMENT}" = "true" ]; then
  # A comment is advisory: a read-only token (for example on a fork pull request)
  # must not turn into a failed gate.
  if ! post_comment; then
    echo "::warning::Could not post the pull request comment (check that the job has pull-requests: write)."
  fi
fi

# --- Gate -----------------------------------------------------------------------

if [ "${gate_status}" = "3" ]; then
  if [ "${FAIL_ON_BREAKING}" = "true" ]; then
    echo "::error::${breaking} breaking change(s) found. See the job summary for details."
    exit 3
  fi
  echo "::warning::${breaking} breaking change(s) found (fail-on-breaking is false)."
fi
