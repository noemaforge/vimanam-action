#!/usr/bin/env bash
# Choose the base revision for `breaking-check` when `base-ref` is not set.
#
# Prints the commit on the first line of stdout and the reason on the second.
# Everything else goes to stderr. Exits 1 when no base is certain to be right:
# a wrong base blames a pull request for other people's changes, or hides its own.
#
#   pull request events   HEAD is the test merge commit: its first parent.
#                         Anything else: the merge base of HEAD and the base branch.
#   merge_group           the event's base_sha.
#   push (others too)     the event's `before`, if it has one.
#
# `pull_request.base.sha` is never the answer: GitHub does not update it each
# time the base branch moves, so it can be older than what is checked out.
#
# Inputs (environment; event values are untrusted): PR_BASE_REF, PR_BASE_SHA,
# PR_HEAD_SHA, PR_NUMBER, MERGE_GROUP_BASE_SHA, EVENT_BEFORE, GITHUB_EVENT_NAME,
# GITHUB_SHA, GITHUB_REPOSITORY, GITHUB_SERVER_URL.
set -euo pipefail

PR_BASE_REF="${PR_BASE_REF:-}"
PR_BASE_SHA="${PR_BASE_SHA:-}"
PR_HEAD_SHA="${PR_HEAD_SHA:-}"
PR_NUMBER="${PR_NUMBER:-}"
MERGE_GROUP_BASE_SHA="${MERGE_GROUP_BASE_SHA:-}"
EVENT_BEFORE="${EVENT_BEFORE:-}"
EVENT="${GITHUB_EVENT_NAME:-}"

readonly ADVICE="Check out with 'fetch-depth: 0' (actions/checkout) before this step, or set base-ref."

fail() {
  echo "::error::$*" >&2
  exit 1
}

choose() {
  printf '%s\n%s\n' "$1" "$2"
  exit 0
}

# Never prints the value: it is untrusted.
check_sha() {
  [[ "$2" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail "$1 is not a commit SHA"
}

commit_of() {
  git rev-parse --verify --quiet "$1^{commit}" || true
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Only the named objects: no tags, and no remote-tracking branch is changed.
fetch() {
  GIT_TERMINAL_PROMPT=0 git fetch --quiet --no-tags --no-recurse-submodules --refmap= "$@" >&2
}

# --- Events that name the base commit -------------------------------------------

if [ -z "${PR_HEAD_SHA}" ]; then
  if [ -n "${MERGE_GROUP_BASE_SHA}" ]; then
    check_sha "merge_group.base_sha" "${MERGE_GROUP_BASE_SHA}"
    choose "${MERGE_GROUP_BASE_SHA}" "the commit that the merge group is built on"
  fi
  if [ -n "${EVENT_BEFORE}" ]; then
    check_sha "the event's 'before'" "${EVENT_BEFORE}"
    choose "${EVENT_BEFORE}" "the commit before the push"
  fi
  fail "no base revision: base-ref is required outside pull_request, merge_group and push events"
fi

# --- Pull requests ----------------------------------------------------------------

check_sha "pull_request.head.sha" "${PR_HEAD_SHA}"
check_sha "pull_request.base.sha" "${PR_BASE_SHA}"
[[ "${PR_NUMBER}" =~ ^[0-9]+$ ]] || fail "pull_request.number is not a number"
# A valid ref name has no control characters and no '[', so it is safe to print.
git check-ref-format "refs/heads/${PR_BASE_REF}" || fail "pull_request.base.ref is not a branch name"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "not inside a Git repository (working directory: $(pwd))"
head="$(commit_of HEAD)"
[ -n "${head}" ] || fail "HEAD does not name a commit"

# Where to fetch from. `origin` can be a fork, whose branches say nothing about
# the base branch. The runner's GITHUB_REPOSITORY is the base repository.
remote="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}"
origin_is_base=false
origin_url="$(git remote get-url origin 2>/dev/null || true)"
origin_url="${origin_url%/}"
case "$(lower "${origin_url%.git}")" in
  *"/$(lower "${GITHUB_REPOSITORY:-}")" | *":$(lower "${GITHUB_REPOSITORY:-}")")
    remote=origin
    origin_is_base=true
    ;;
esac

# The test merge commit has two parents: the base branch and the pull request's
# head. Read them from the commit itself, because a shallow clone hides them.
# Being a merge is not enough: the head of a pull request can be one as well.
parents="$(git cat-file commit "${head}" | awk '/^$/ { body = 1 } !body && $1 == "parent" { printf "%s ", $2 }')"
read -r first second more <<< "${parents}" || true
if [ "${second}" = "${PR_HEAD_SHA}" ] && [ -z "${more}" ] &&
  { [ "${head}" = "${GITHUB_SHA:-}" ] || [ "${head}" = "$(commit_of "refs/remotes/pull/${PR_NUMBER}/merge")" ]; }; then
  if [ -z "$(commit_of 'HEAD^1')" ]; then
    # actions/checkout fetches one commit by default. Take one level more: the
    # commit alone is not enough, vimanam needs it to be connected to HEAD.
    echo "The checkout has no history. Fetching the parents of the test merge commit." >&2
    fetch --depth=2 "${remote}" "${head}" || true
  fi
  [ "$(commit_of 'HEAD^1')" = "${first}" ] ||
    fail "the history is too shallow: the first parent of the pull request's test merge commit (${first}) is missing and could not be fetched. ${ADVICE}"
  choose "${first}" "HEAD is the test merge commit of pull request #${PR_NUMBER}; this is its first parent, the base branch it is merged into"
fi

if [ "${EVENT}" = "pull_request_target" ] && [ "${head}" = "${GITHUB_SHA:-}" ]; then
  fail "pull_request_target checks out the base repository's own branch, not the pull request, so there is nothing to compare. Run breaking-check on pull_request, or set base-ref."
fi

shallow_file="$(git rev-parse --git-path shallow)"

# Compare HEAD with the base branch at commit $1. Sets `found` to:
#   one        `bases` is the merge base
#   several    more than one merge base (criss-cross merges)
#   none       no common history
#   unknown    a shallow clone hides commits that could change the answer
look() {
  local tip="$1" exclude=() base between
  bases="$(git merge-base --all "${head}" "${tip}" || true)"
  while IFS= read -r base; do
    if [ -n "${base}" ]; then exclude+=("^${base}"); fi
  done <<< "${bases}"
  # The answer is certain if nothing is cut off between the merge base and either
  # side. A better merge base could be behind such a cut.
  if [ -s "${shallow_file}" ]; then
    between="$(git rev-list "${head}" "${tip}" ${exclude[@]+"${exclude[@]}"})"
    if printf '%s\n' "${between}" |
      awk 'NR == FNR { cut[$1]; next } $1 in cut { hit = 1 } END { exit !hit }' "${shallow_file}" -; then
      found=unknown
      return
    fi
  fi
  case "${#exclude[@]}" in
    0) found=none ;;
    1) found=one ;;
    *) found=several ;;
  esac
}

found=unknown
bases=""
tip=""
if [ "${origin_is_base}" = "true" ]; then
  tip="$(commit_of "refs/remotes/origin/${PR_BASE_REF}")"
fi
if [ -n "${tip}" ]; then
  look "${tip}"
fi
if [ "${found}" = "unknown" ]; then
  # Fetch the base branch when that is known to be a small step: in a full clone,
  # or if a shallow one goes back to a commit of the base branch. Otherwise Git
  # would send the whole history, and the result would still be uncertain.
  if [ ! -s "${shallow_file}" ] || git merge-base --is-ancestor "${PR_BASE_SHA}" "${head}" 2>/dev/null; then
    echo "Fetching the base branch ${PR_BASE_REF}." >&2
    fetch "${remote}" "refs/heads/${PR_BASE_REF}" ||
      fail "could not fetch the base branch ${PR_BASE_REF}, which is needed to find the merge base. ${ADVICE}"
    look "$(commit_of FETCH_HEAD)"
  fi
fi

case "${found}" in
  unknown) fail "the history is too shallow to find the merge base of HEAD and the base branch ${PR_BASE_REF}. ${ADVICE}" ;;
  none) fail "HEAD and the base branch ${PR_BASE_REF} have no common history. Set base-ref (also when working-directory is a different repository)." ;;
  several) fail "HEAD and the base branch ${PR_BASE_REF} have more than one merge base, and each can give a different answer. Check out the pull request's test merge commit (the default of actions/checkout on pull_request), or set base-ref." ;;
esac
if [ "${bases}" = "${head}" ]; then
  fail "HEAD is already part of the base branch ${PR_BASE_REF}, so it would be compared with itself. Check out the pull request, or set base-ref (for example if the pull request is already merged)."
fi
choose "${bases}" "HEAD is not the test merge commit of pull request #${PR_NUMBER}; this is the merge base of HEAD and the base branch ${PR_BASE_REF}"
