#!/usr/bin/env bash
# Choose the base revision for `breaking-check` when `base-ref` is not set.
#
# Prints the commit on the first line of stdout and the reason on the second.
# Everything else goes to stderr. Exits 1 when it cannot find a clear base:
# a wrong base blames a pull request for other people's changes, or hides its own.
#
#   pull request events   HEAD is the test merge commit, or the commit that merged
#                         the pull request: its first parent.
#                         Anything else: the merge base of HEAD and the base branch.
#   merge_group           the event's base_sha.
#   push (others too)     the event's `before`, if it has one.
#
# `pull_request.base.sha` is not a safe answer: GitHub does not update it each time
# the base branch moves, so it can be older than what is checked out. It only serves
# as a commit that is known to be on the base branch.
#
# breaking-check.sh runs this. It has checked the repository, and afterwards it
# restores what a fetch changes in it.
#
# Inputs (environment; event values are untrusted): PR_BASE_REF, PR_BASE_SHA,
# PR_HEAD_SHA, PR_NUMBER, PR_COMMITS, PR_MERGED, PR_MERGE_COMMIT_SHA,
# MERGE_GROUP_BASE_SHA, EVENT_BEFORE, GITHUB_EVENT_NAME, GITHUB_SHA,
# GITHUB_REPOSITORY, GITHUB_SERVER_URL.
set -euo pipefail

PR_BASE_REF="${PR_BASE_REF:-}"
PR_BASE_SHA="${PR_BASE_SHA:-}"
PR_HEAD_SHA="${PR_HEAD_SHA:-}"
PR_NUMBER="${PR_NUMBER:-}"
PR_COMMITS="${PR_COMMITS:-}"
PR_MERGED="${PR_MERGED:-}"
PR_MERGE_COMMIT_SHA="${PR_MERGE_COMMIT_SHA:-}"
MERGE_GROUP_BASE_SHA="${MERGE_GROUP_BASE_SHA:-}"
EVENT_BEFORE="${EVENT_BEFORE:-}"
EVENT="${GITHUB_EVENT_NAME:-}"

readonly ADVICE="Check out with 'fetch-depth: 0' (actions/checkout) before this step, or set base-ref."

fail() {
  local LC_ALL=C text="$*"
  if [[ "${text}" == *[[:cntrl:]]* ]]; then
    text="$(printf '%s' "${text}" | LC_ALL=C tr '[:cntrl:]' '?')"
  fi
  while [[ "${text}" == *"##["* ]]; do
    text="${text%%"##["*}## [${text#*"##["}"
  done
  echo "::error::${text}" >&2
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
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# Fetch commits by SHA, so no remote-tracking branch changes. No tags, even if the
# remote is configured for them. No clean-up in the background, because
# breaking-check.sh restores files afterwards.
fetch() {
  GIT_TERMINAL_PROMPT=0 git -c gc.auto=0 -c maintenance.auto=false -c fetch.writeCommitGraph=false \
    fetch --quiet --no-tags --no-recurse-submodules "$@" >&2
}

# Host, owner and name of a remote URL, to compare two of them:
# https://github.com/o/r.git, git@github.com:o/r, ssh://git@github.com:22/o/r
# and ssh://git@ssh.github.com:443/o/r are equal.
repository_key() {
  local url host rest
  url="$(lower "${1%/}")"
  url="${url%.git}"
  url="${url%/}"
  case "${url}" in
    *://*)
      url="${url#*://}"
      case "${url}" in
        */*)
          host="${url%%/*}"
          rest="${url#*/}"
          host="${host##*@}"
          url="${host%%:*}/${rest}"
          ;;
        *)
          host="${url##*@}"
          url="${host%%:*}"
          ;;
      esac
      ;;
    *)
      host="${url%%:*}"
      if [ "${host}" != "${url}" ]; then
        host="${host##*@}"
        rest="${url#*:}"
        url="${host}/${rest#/}"
      fi
      ;;
  esac
  case "${url}" in
    ssh.github.com/*) url="${url#ssh.}" ;;
  esac
  printf '%s' "${url}"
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
  fail "no base revision: base-ref is required outside pull request, merge_group and push events"
fi

# --- Pull requests ----------------------------------------------------------------

check_sha "pull_request.head.sha" "${PR_HEAD_SHA}"
check_sha "pull_request.base.sha" "${PR_BASE_SHA}"
[[ "${PR_NUMBER}" =~ ^[0-9]+$ ]] || fail "pull_request.number is not a number"
# A valid ref name has no control characters and no '[', so it is safe to print.
git check-ref-format "refs/heads/${PR_BASE_REF}" || fail "pull_request.base.ref is not a branch name"

head="$(commit_of HEAD)"
[ -n "${head}" ] || fail "HEAD does not name a commit"

# Where to fetch from. `origin` can be a fork, whose branches say nothing about
# the base branch. The runner's GITHUB_REPOSITORY is the base repository.
server_url="${GITHUB_SERVER_URL:-https://github.com}"
remote="${server_url%/}/${GITHUB_REPOSITORY:-}"
base_key="$(repository_key "${remote}")"
if [ "$(repository_key "$(git remote get-url origin 2>/dev/null || true)")" = "${base_key}" ]; then
  remote=origin
fi

# Read the parents from the commit itself, because a shallow clone hides them.
parents="$(git cat-file commit "${head}" | awk 'NR == 1 && /^tree / { next } !done && /^parent / { printf "%s ", $2; next } { done = 1 }')"
read -r first second more <<< "${parents}" || true

# Choose the first parent of HEAD. $1 says what HEAD is.
choose_first_parent() {
  if [ -z "$(commit_of 'HEAD^1')" ]; then
    # actions/checkout fetches one commit by default. Take one level more: the
    # parent alone is not enough, vimanam needs it to be connected to HEAD.
    echo "The checkout has no history. Fetching the parents of HEAD." >&2
    fetch --depth=2 "${remote}" "${head}" || true
  fi
  [ "$(commit_of 'HEAD^1')" = "${first}" ] ||
    fail "the history is too shallow: the first parent of HEAD (${first}) is missing and could not be fetched. ${ADVICE}"
  choose "${first}" "HEAD is $1 pull request #${PR_NUMBER}; this is its first parent, the base branch without the pull request"
}

if [ "${EVENT}" = "pull_request_target" ] && [ "${head}" = "${GITHUB_SHA:-}" ] &&
  [ "${head}" != "$(commit_of "refs/remotes/pull/${PR_NUMBER}/merge")" ]; then
  fail "pull_request_target checks out the base branch, not the pull request, so there is nothing to compare. Run breaking-check on pull_request, or set base-ref."
fi

# The test merge commit has two parents: the base branch and the pull request's
# head. Being a merge is not enough: the head of a pull request can be one as well.
# After a merge, merge_commit_sha (or GITHUB_SHA) is the real merge commit, which
# has the same parents.
if [ "${second}" = "${PR_HEAD_SHA}" ] && [ -z "${more}" ] &&
  { [ "${head}" = "${GITHUB_SHA:-}" ] ||
    [ "${head}" = "$(commit_of "refs/remotes/pull/${PR_NUMBER}/merge")" ] ||
    { [ "${PR_MERGED}" = "true" ] && [ "${head}" = "${PR_MERGE_COMMIT_SHA}" ]; }; }; then
  if [ "${PR_MERGED}" = "true" ] && [ "${head}" = "${PR_MERGE_COMMIT_SHA}" ]; then
    choose_first_parent "the commit that merged"
  fi
  choose_first_parent "the test merge commit of"
fi

# A pull request of one commit that was squashed or rebased is one commit on the
# base branch. With more commits the event does not say whether they were squashed
# (one commit) or rebased (several), so the first parent is not a sure answer.
if [ "${PR_MERGED}" = "true" ] && [ "${PR_COMMITS}" = 1 ] && [ "${head}" = "${PR_MERGE_COMMIT_SHA}" ] &&
  [ -n "${first}" ] && [ -z "${second}" ]; then
  choose_first_parent "the commit that merged"
fi

shallow_file="$(git rev-parse --git-path shallow)"

# Compare HEAD with the base branch at commit $1. Sets `found` to:
#   one        `bases` is the merge base
#   several    more than one merge base (criss-cross merges)
#   none       no common history
#   unknown    a shallow clone hides commits that could change the answer
# Checks each status itself: errexit is off when a caller is part of a condition.
look() {
  local tip="$1" count=0 base between status=0
  bases="$(git merge-base --all "${head}" "${tip}")" || status=$?
  [ "${status}" -le 1 ] || fail "git merge-base failed"
  while IFS= read -r base; do
    if [ -n "${base}" ]; then count=$((count + 1)); fi
  done <<< "${bases}"
  # The answer is certain if nothing is cut off between each merge base and
  # either side. A cut under one apparent merge base can also make an older
  # ancestor look like a second merge base.
  if [ -s "${shallow_file}" ]; then
    if [ "${count}" = 0 ]; then
      between="$(git rev-list "${head}" "${tip}")" || fail "git rev-list failed"
      if printf '%s\n' "${between}" |
        awk 'NR == FNR { cut[$1]; next } $1 in cut { hit = 1 } END { exit !hit }' "${shallow_file}" -; then
        found=unknown
        return 0
      fi
    else
      while IFS= read -r base; do
        [ -n "${base}" ] || continue
        between="$(git rev-list "${head}" "${tip}" "^${base}")" || fail "git rev-list failed"
        if printf '%s\n' "${between}" |
          awk 'NR == FNR { cut[$1]; next } $1 in cut { hit = 1 } END { exit !hit }' "${shallow_file}" -; then
          found=unknown
          return 0
        fi
      done <<< "${bases}"
    fi
  fi
  case "${count}" in
    0) found=none ;;
    1) found=one ;;
    *) found=several ;;
  esac
}

# The base branch as the checkout saw it, if that is as good as asking now. A
# remote-tracking branch is not: in a reused workspace it can be older than the
# commits in HEAD. FETCH_HEAD lists what one fetch got at one moment (assuming
# `git fetch --append` did not combine fetches from different times, which leaves
# the same file format). If that is the base branch and also HEAD, then the branch
# is not older than HEAD.
base_at_checkout() {
  local file line text tip=""
  file="$(git rev-parse --git-path FETCH_HEAD)"
  [ -s "${file}" ] || return 0
  while IFS= read -r line; do
    text="${line##*$'\t'}"
    case "${text}" in
      "branch '${PR_BASE_REF}' of "*)
        if [ "$(repository_key "${text#"branch '${PR_BASE_REF}' of "}")" = "${base_key}" ]; then
          tip="${line%%$'\t'*}"
        fi
        ;;
    esac
  done < "${file}"
  [ -n "${tip}" ] || return 0
  # base.sha was already on the base branch when the event fired, so a commit
  # behind it came from an earlier fetch (for example before `git fetch --append`).
  if [ "${tip}" != "${PR_BASE_SHA}" ] && git merge-base --is-ancestor "${tip}" "${PR_BASE_SHA}" 2>/dev/null; then
    return 0
  fi
  # Prints HEAD unless something in the list contains it. Peel tags to commits and
  # skip tags of blobs or trees, which would make `git rev-list` fail.
  line="$(
    {
      echo "${head}"
      awk '{ print $1 "^{commit}" }' "${file}" |
        git cat-file --batch-check='%(objectname)' 2>/dev/null |
        awk 'NF == 1 { print "^" $1 }'
    } | git rev-list --max-count=1 --stdin 2>/dev/null
  )" || return 0
  if [ -z "${line}" ]; then commit_of "${tip}"; fi
}

# Look at the base branch as it is now. Fails if the base repository cannot be read.
look_at_remote() {
  local refs tip
  refs="$(GIT_TERMINAL_PROMPT=0 git ls-remote "${remote}" "refs/heads/${PR_BASE_REF}")" || return 1
  # The argument is a pattern, which can match the end of a longer name.
  tip="$(printf '%s\n' "${refs}" | REF="refs/heads/${PR_BASE_REF}" awk '$2 == ENVIRON["REF"] { print $1 }')"
  [ -n "${tip}" ] || return 1
  # It can be here without its history: an earlier step fetched it with less.
  if git rev-list --quiet "${tip}" "^${head}" 2>/dev/null; then
    look "${tip}"
    [ "${found}" = "unknown" ] || { base_tip="${tip}"; return 0; }
  fi
  # Fetch when that is known to be a small step: in a full clone, or if a shallow
  # one goes back to a commit shared with base.sha. Otherwise Git would send the
  # whole history, and the result would still be uncertain.
  if [ ! -s "${shallow_file}" ] || git merge-base "${head}" "${PR_BASE_SHA}" >/dev/null 2>&1; then
    echo "Fetching the base branch ${PR_BASE_REF}." >&2
    fetch "${remote}" "${tip}" || return 1
    look "${tip}"
    base_tip="${tip}"
  fi
}

found=unknown
bases=""
base_tip=""
at_checkout="$(base_at_checkout)"
if ! look_at_remote; then
  [ -n "${at_checkout}" ] ||
    fail "could not read the base branch ${PR_BASE_REF} from ${GITHUB_REPOSITORY:-the base repository}, which is needed to find the merge base. It may be deleted or renamed, or this step has no credentials for it (persist-credentials: false, or a checkout of a fork). Set base-ref to a commit in the clone."
  echo "::warning::Could not read the base branch ${PR_BASE_REF}. Using it as this checkout fetched it, at ${at_checkout}." >&2
  base_tip="${at_checkout}"
  look "${base_tip}"
fi

reason="the merge base of HEAD and the base branch ${PR_BASE_REF}"

# The pull request can be merged while this runs. HEAD is then part of the base
# branch, which has a commit that brought it in: the oldest one on its first-parent
# line that contains HEAD. Its first parent is the base branch before that, assuming
# no other branch forked from after base.sha merged HEAD and then became the base
# branch. At least, that first parent must still contain base.sha.
if [ "${found}" = "one" ] && [ "${bases}" = "${head}" ]; then
  after_head="$(git rev-list --first-parent "${head}..${base_tip}" | awk '{ last = $1 } END { print last }')"
  if [ "${second}" = "${PR_HEAD_SHA}" ] && [ -z "${more}" ] &&
    { [ "${head}" = "${base_tip}" ] ||
      { [ -n "${after_head}" ] && [ "$(commit_of "${after_head}^1")" = "${head}" ]; }; }; then
    merged_by="${head}"
  else
    merged_by="$(
      { git rev-list --ancestry-path "${head}..${base_tip}" && echo - && git rev-list --first-parent "${head}..${base_tip}"; } |
        awk '$1 == "-" { line = 1; next } !line { contains[$1]; next } $1 in contains { oldest = $1 } END { print oldest }'
    )"
  fi
  before=""
  if [ -n "${merged_by}" ]; then before="$(commit_of "${merged_by}^1")"; fi
  if [ -n "${merged_by}" ] && [ -z "${before}" ] && [ -s "${shallow_file}" ]; then
    found=unknown
  elif [ -n "${before}" ] && git merge-base --is-ancestor "${PR_BASE_SHA}" "${before}" 2>/dev/null; then
    look "${before}"
    reason="the merge base of HEAD and the base branch ${PR_BASE_REF} before ${merged_by} merged HEAD"
  elif [ -n "${before}" ] && [ -s "${shallow_file}" ] &&
    git rev-list "${before}" |
      awk 'NR == FNR { cut[$1]; next } $1 in cut { hit = 1 } END { exit !hit }' "${shallow_file}" -; then
    found=unknown
  fi
fi

case "${found}" in
  unknown) fail "the history is too shallow to find the merge base of HEAD and the base branch ${PR_BASE_REF}. ${ADVICE}" ;;
  none) fail "HEAD and the base branch ${PR_BASE_REF} have no common history. Set base-ref (also when working-directory is a different repository)." ;;
  several) fail "HEAD and the base branch ${PR_BASE_REF} have more than one merge base, and each can give a different answer. Check out the pull request's test merge commit (the default of actions/checkout on pull_request), or set base-ref." ;;
esac
if [ "${bases}" = "${head}" ]; then
  fail "HEAD is already part of the base branch ${PR_BASE_REF}, and the commit before the pull request is not certain. Check out the pull request, or set base-ref (for example if the pull request is already merged)."
fi

if ! git merge-base --is-ancestor "${PR_HEAD_SHA}" "${head}" 2>/dev/null; then
  if [ -s "${shallow_file}" ]; then
    echo "::warning::HEAD may not contain the head of pull request #${PR_NUMBER} (${PR_HEAD_SHA}): it is not in this shallow clone's history. If it does not, this check says nothing about the pull request." >&2
  else
    echo "::warning::HEAD does not contain the head of pull request #${PR_NUMBER} (${PR_HEAD_SHA}), so this check says nothing about it. Check out the pull request." >&2
  fi
fi
choose "${bases}" "HEAD is not the test merge commit of pull request #${PR_NUMBER}; this is ${reason}"
