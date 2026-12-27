#!/usr/bin/env bash
# Test how breaking-check chooses the base revision, on small Git repositories and
# with the event values that GitHub would send. Needs `vimanam` on PATH: every case
# runs the real comparison, so it also proves that a shallow history is enough.
#
# Usage: tests/base-ref.sh DEST   (DEST is deleted first)
set -euo pipefail

dest="${1:?usage: base-ref.sh DEST}"
here="$(cd "$(dirname "$0")" && pwd)"
check="${here}/../scripts/breaking-check.sh"

rm -rf "${dest}"
mkdir -p "${dest}/with a space"
dest="$(cd "${dest}/with a space" && pwd)"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="vimanam-action fixtures" GIT_AUTHOR_EMAIL="fixtures@example.invalid"
export GIT_COMMITTER_NAME="${GIT_AUTHOR_NAME}" GIT_COMMITTER_EMAIL="${GIT_AUTHOR_EMAIL}"

readonly SPEC_PATH="api specs/openapi.json"
readonly ZERO=0000000000000000000000000000000000000000

# --- History --------------------------------------------------------------------

# "server" stands in for github.com: acme/pets is the base repository and
# someone/pets a fork of it.
server="${dest}/server"
base_repo="${server}/acme/pets.git"
fork_repo="${server}/someone/pets.git"
seed="${dest}/seed"
git init -q --bare "${base_repo}"
git init -q --bare "${fork_repo}"
git -C "${base_repo}" config uploadpack.allowAnySHA1InWant true
git -C "${fork_repo}" config uploadpack.allowAnySHA1InWant true
git init -q -b main "${seed}"
cd "${seed}"

spec() {
  mkdir -p "$(dirname "${SPEC_PATH}")"
  cp "${here}/fixtures/$1/openapi.json" "${SPEC_PATH}"
}

# save MESSAGE: commit everything and print the commit
save() {
  git add -A
  git commit -q --allow-empty -m "$1"
  git rev-parse HEAD
}

# note NAME: a commit that does not touch the spec
note() {
  echo "$1" > "$1.txt"
  save "$1"
}

# merge COMMIT...: merge into HEAD and print the commit
merge() {
  git merge -q --no-ff --no-edit "$@" >/dev/null
  git rev-parse HEAD
}

# pull NUMBER HEAD BASE: publish a pull request and print its test merge commit
pull() {
  local merged
  git checkout -q --detach "$3"
  merged="$(merge "$2")"
  git push -q "${base_repo}" "$2:refs/pull/$1/head" "${merged}:refs/pull/$1/merge"
  echo "${merged}"
}

spec base
old_base="$(save "base spec")"
git push -q "${fork_repo}" main

# #1: does not touch the spec. The base branch moves on with a breaking change.
git checkout -q -b topic
topic="$(note topic)"
git checkout -q main
spec head
new_base="$(save "breaking change of another pull request")"
git push -q "${base_repo}" main
topic_merge="$(pull 1 "${topic}" main)"

# #2: its head is itself a merge commit, of the base branch into the topic.
git checkout -q -b updated "${topic}"
updated="$(merge main)"
updated_merge="$(pull 2 "${updated}" main)"

# #3: a merge whose second parent is far ahead of the base branch, so that a
# shallow clone sees an old common commit but not the right one.
git checkout -q -b long main
note long-1 >/dev/null
note long-2 >/dev/null
note long-3 >/dev/null
git checkout -q -b hidden "${old_base}"
note hidden >/dev/null
hidden="$(merge long)"
pull 3 "${hidden}" main >/dev/null

# #4: renames the spec.
git checkout -q -b renamed main
git mv "${SPEC_PATH}" "api specs/renamed.json"
renamed="$(save "rename the spec")"
renamed_merge="$(pull 4 "${renamed}" main)"

# #5: criss-cross merges, so two merge bases.
git checkout -q -b crossed "${old_base}"
left="$(note left)"
git checkout -q -b cross "${old_base}"
right="$(note right)"
git checkout -q crossed
merge "${right}" >/dev/null
crossed="$(note crossed)"
git checkout -q cross
merge "${left}" >/dev/null
cross="$(note cross)"
git push -q "${base_repo}" cross
crossed_merge="$(pull 5 "${crossed}" cross)"

# #6: no common history.
git checkout -q --orphan unrelated
unrelated="$(save "unrelated")"
git push -q "${base_repo}" "${unrelated}:refs/pull/6/head"

# #7: merged into the branch "release" with a merge commit, and "release" moved on.
# Its head has a breaking change.
git checkout -q -b late "${old_base}"
spec head
late="$(save "breaking change")"
git checkout -q -b release "${old_base}"
release_before="$(note release-1)"
late_merge="$(merge "${late}")"
note release-2 >/dev/null
git push -q "${base_repo}" release "${late}:refs/pull/7/head"

# #9: #1 again, for "release". That branch is several commits ahead.
release="$(git rev-parse release)"
release_merge="$(pull 9 "${topic}" release)"

# #8: the same change, squashed into the branch "squashed".
git checkout -q -b squashed "${old_base}"
spec head
squashed="$(save "breaking change (#8)")"
git push -q "${base_repo}" squashed "${late}:refs/pull/8/head"

# A merge of the head of #1 into a branch that is not the base branch.
git checkout -q -b other main
note other >/dev/null
other_merge="$(merge "${topic}")"
git push -q "${base_repo}" other

# A commit whose header has an indented "parent" line (as in gpgsig or mergetag).
indented_parent="$(
  printf 'tree %s\nparent %s\nauthor A <a@example.invalid> 1 +0000\ncommitter A <a@example.invalid> 1 +0000\ngpgsig -----BEGIN-----\n parent %s\n -----END-----\n\nindented header\n' \
    "$(git rev-parse "${new_base}^{tree}")" "${new_base}" "${topic}" |
    git hash-object -t commit -w --stdin
)"
git push -q "${base_repo}" "${indented_parent}:refs/heads/indented"

git tag -m "a tag" a-tag "${new_base}"
git push -q "${base_repo}" a-tag

# A base branch with a name that a careless script would run.
# shellcheck disable=SC2016 # not expanded on purpose
hostile='rel;$(touch${IFS}pwned)`touch${IFS}pwned`'
git push -q "${base_repo}" "${old_base}:refs/heads/${hostile}"

# --- Harness --------------------------------------------------------------------

work="${dest}/clone"
log="${dest}/log"
failures=0

# clone DEPTH REFSPEC [REPOSITORY]: check out one ref as actions/checkout does.
# Depth 0 also fetches all branches. A pull request ref keeps its tracking ref.
clone() {
  local url="file://${3:-${base_repo}}" ref="$2" commit
  cd "${dest}"
  rm -rf "${work}"
  git init -q "${work}"
  cd "${work}"
  git remote add origin "${url}"
  if [ "$1" = 0 ]; then
    git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
    git fetch -q origin "${ref}"
  else
    git fetch -q --no-tags --depth="$1" origin "${ref}"
  fi
  commit="$(git rev-parse FETCH_HEAD)"
  case "${ref}" in
    refs/heads/*) git update-ref "refs/remotes/origin/${ref#refs/heads/}" "${commit}" ;;
    refs/pull/*) git update-ref "refs/remotes/pull/${ref#refs/pull/}" "${commit}" ;;
  esac
  git checkout -q --detach "${commit}"
}

# event NAME SHA: the event name and GITHUB_SHA. Clears every other value.
event() {
  name="$1" sha="$2" input="" spec_path="${SPEC_PATH}"
  pr_number="" pr_head="" pr_base="" pr_base_ref="" before="" group_base=""
  pr_commits="" pr_merged="" pr_merge_sha="" settings=(TESTED=1)
}

# pr NUMBER HEAD: pull request values, with a base.sha from before the base moved on
pr() {
  pr_number="$1" pr_head="$2" pr_base="${old_base}" pr_base_ref=main
}

run() {
  status=0
  : > "${dest}/output"
  env GITHUB_EVENT_NAME="${name}" GITHUB_SHA="${sha}" GITHUB_REPOSITORY=acme/pets \
    GITHUB_SERVER_URL="file://${server}" GITHUB_OUTPUT="${dest}/output" GITHUB_STEP_SUMMARY= \
    RUNNER_TEMP="${dest}" SPEC="${spec_path}" BASE_REF="${input}" PR_NUMBER="${pr_number}" \
    PR_HEAD_SHA="${pr_head}" PR_BASE_SHA="${pr_base}" PR_BASE_REF="${pr_base_ref}" \
    EVENT_BEFORE="${before}" MERGE_GROUP_BASE_SHA="${group_base}" \
    PR_COMMITS="${pr_commits}" PR_MERGED="${pr_merged}" PR_MERGE_COMMIT_SHA="${pr_merge_sha}" \
    "${settings[@]}" bash "${check}" > "${log}" 2>&1 || status=$?
}

# expect TITLE STATUS TEXT...: run the check and compare its exit status and log
expect() {
  local title="$1" want="$2" text ok=true
  shift 2
  run
  [ "${status}" = "${want}" ] || ok=false
  for text in "$@"; do
    grep -qF -- "${text}" "${log}" || ok=false
  done
  if [ "${ok}" = "true" ]; then
    echo "ok - ${title}"
  else
    echo "not ok - ${title} (exit ${status}, expected ${want} and: $*)"
    # Indented, so that the runner does not read workflow commands in it.
    sed 's/^/    | /' "${log}"
    failures=$((failures + 1))
  fi
}

holds() {
  local title="$1"
  shift
  if "$@"; then
    echo "ok - ${title}"
  else
    echo "not ok - ${title}"
    failures=$((failures + 1))
  fi
}

not_in_log() {
  ! grep -qF -- "$1" "${log}"
}

no_temp_reports() {
  local files
  shopt -s nullglob
  files=("${dest}"/vimanam-breaking-check.* "${dest}"/vimanam-git-state.*)
  shopt -u nullglob
  [ "${#files[@]}" = 0 ]
}

# The base repository cannot be read between these two.
offline() { mv "${base_repo}" "${base_repo}.away"; }
online() { mv "${base_repo}.away" "${base_repo}"; }

# What a later step sees of the clone
clone_state() {
  git for-each-ref
  git rev-list --all | sort
  git rev-list --count HEAD
  cat .git/shallow .git/FETCH_HEAD 2>/dev/null || true
}

readonly DEPTH_ADVICE="fetch-depth: 0"

# --- Pull requests, test merge checked out ----------------------------------------

for depth in 0 1 2; do
  clone "${depth}" refs/pull/1/merge
  event pull_request "${topic_merge}"
  pr 1 "${topic}"
  expect "test merge at depth ${depth}: first parent" 0 "Base revision: ${new_base} (HEAD is the test merge commit"
done

clone 0 refs/pull/1/merge
event pull_request "${topic_merge}"
pr 1 "${topic}"
input="${old_base}"
expect "an explicit base-ref wins, and base.sha does blame the pull request" 3 "Base revision: ${old_base} (the base-ref input)"

clone 1 refs/pull/2/merge
event pull_request "${updated_merge}"
pr 2 "${updated}"
expect "test merge of a head that is a merge" 0 "Base revision: ${new_base} (HEAD is the test merge commit"

clone 1 refs/pull/4/merge
event pull_request "${renamed_merge}"
pr 4 "${renamed}"
spec_path="api specs/renamed.json"
expect "test merge at depth 1: a renamed spec is followed" 0 "Base revision: ${new_base} (HEAD is the test merge commit"

clone 1 refs/pull/5/merge
event pull_request "${crossed_merge}"
pr 5 "${crossed}"
pr_base_ref=cross
expect "test merge of criss-cross history" 0 "Base revision: ${cross} (HEAD is the test merge commit"

clone 1 refs/pull/1/merge
event pull_request "${topic_merge}"
pr 1 "${topic}"
offline
expect "test merge at depth 1 that cannot be fetched" 1 "too shallow" "${DEPTH_ADVICE}"
online

# Without refs/remotes/pull/1/merge, only GITHUB_SHA identifies the test merge.
clone 1 "${topic_merge}"
expect "test merge that only GITHUB_SHA identifies" 0 "Base revision: ${new_base} (HEAD is the test merge commit"

clone 0 "${other_merge}"
expect "a merge of the pull request head that is not the test merge" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"

clone 0 refs/heads/indented
event pull_request "${indented_parent}"
pr 1 "${topic}"
expect "an indented parent line in a commit header is not a parent" 0 \
  "::warning::HEAD does not contain the head of pull request #1" \
  "Base revision: ${new_base} (HEAD is not the test merge commit"

clone 1 refs/pull/1/merge
git fetch -q --no-tags origin '+refs/heads/main:refs/remotes/origin/main'
git config remote.origin.tagOpt --tags
clone_state > "${dest}/before"
holds "the clone has the history of the base branch" test "$(git rev-list --count origin/main)" = 2
expect "test merge at depth 1, base branch fetched separately" 0 "Fetching the parents" "Base revision: ${new_base}"
clone_state > "${dest}/after"
holds "the clone is as deep as before, with the same refs" cmp "${dest}/before" "${dest}/after"
spec_path=missing.json
expect "a check that fails after fetching" 1 "Fetching the parents" "vimanam diff failed"
clone_state > "${dest}/after"
holds "the clone is as deep as before when the check fails" cmp "${dest}/before" "${dest}/after"

# The first check leaves the base commit in the clone, but not its history.
clone 1 refs/pull/9/merge
event pull_request "${release_merge}"
pr 9 "${topic}"
pr_base_ref=release
expect "one job, first check" 0 "Base revision: ${release} (HEAD is the test merge commit"
expect "one job, second check" 0 "Base revision: ${release} (HEAD is the test merge commit"
git fetch -q --no-tags --depth=2 origin "${topic}"
git checkout -q --detach "${topic}"
expect "one job, then the pull request head" 0 "Fetching the base branch release" "Base revision: ${old_base}"

# --- Pull requests, something else checked out --------------------------------------

clone 0 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
pr_base="${new_base}"
expect "pull request head: merge base" 0 "Base revision: ${old_base} (HEAD is not the test merge commit"

clone 0 "${updated}"
event pull_request "${updated_merge}"
pr 2 "${updated}"
expect "pull request head that is a merge: merge base, not its first parent" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"

clone 2 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
expect "pull request head at a sufficient depth" 0 "Base revision: ${old_base} (HEAD is not the test merge commit"

clone 2 "${topic}"
git config remote.origin.tagOpt --tags
clone_state > "${dest}/before"
expect "pull request head at a sufficient depth, base branch fetched" 0 "Fetching the base branch main" "Base revision: ${old_base}"
clone_state > "${dest}/after"
holds "fetching the base branch leaves refs and depth alone" cmp "${dest}/before" "${dest}/after"

clone 2 "${topic}"
git fetch -q --no-tags --depth=2 origin "${release_before}"
clone_state > "${dest}/before"
event pull_request "${release_merge}"
pr 9 "${topic}"
pr_base="${release_before}"
pr_base_ref=release
expect "pull request head in a shallow clone when the base branch moved past base.sha" 0 \
  "Fetching the base branch release" "Base revision: ${old_base}"
clone_state > "${dest}/after"
holds "fetching the moved base branch leaves refs and depth alone" cmp "${dest}/before" "${dest}/after"

clone 1 "${topic}"
git fetch -q --no-tags --depth=1 origin "${release_before}"
event pull_request "${release_merge}"
pr 9 "${topic}"
pr_base="${release_before}"
pr_base_ref=release
expect "pull request head at depth 1 when base.sha is also shallow" 1 "too shallow" "${DEPTH_ADVICE}"
holds "shallow failure does not fetch the whole base branch" not_in_log "Fetching the base branch"

clone 1 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
expect "pull request head at depth 1" 1 "too shallow" "${DEPTH_ADVICE}"

clone 3 "${hidden}"
event pull_request "${topic_merge}"
pr 3 "${hidden}"
holds "the shallow clone does see an old common commit" git merge-base --is-ancestor "${old_base}" HEAD
expect "a shallow clone that hides the right merge base" 1 "too shallow" "${DEPTH_ADVICE}"

# A shallow cut under one apparent merge base can make an older common ancestor
# look like a second merge base; report shallow history, not criss-cross merges.
clone 2 "${hidden}"
git fetch -q --no-tags --depth=2 origin "${topic}"
git checkout -q --detach "${hidden}"
event pull_request "${topic_merge}"
pr 3 "${hidden}"
pr_base_ref=other
expect "a shallow cut that creates two apparent merge bases" 1 "too shallow" "${DEPTH_ADVICE}"

clone 0 "${hidden}"
expect "the same pull request with its full history" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"

git -C "${seed}" push -q "${fork_repo}" "${updated}:refs/heads/updated"
clone 0 "${updated}" "${fork_repo}"
event pull_request "${updated_merge}"
pr 2 "${updated}"
expect "a fork's own, older main is not the base branch" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"
holds "a full clone stays full" test "$(git rev-parse --is-shallow-repository)" = false

# A reused workspace: origin/main is from an earlier run, older than the fork point.
clone 0 "${updated}"
event pull_request "${updated_merge}"
pr 2 "${updated}"
git update-ref refs/remotes/origin/main "${old_base}"
expect "an old origin/main is not the base branch" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"
offline
expect "an old origin/main is not used when the base branch cannot be read" 1 "could not read the base branch main" "Set base-ref"
printf "%s\t\tbranch 'main' of file://%s\n" "${old_base}" "${server}/acme/pets" > .git/FETCH_HEAD
expect "an old fetch of the base branch is not used either" 1 "could not read the base branch main"
online

# As actions/checkout with fetch-depth: 0 does for a branch or a pull request ref.
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*' '+refs/pull/2/head:refs/remotes/pull/2/head'
offline
expect "the base branch from the same fetch as HEAD, without access" 0 \
  "::warning::Could not read the base branch main. Using it as this checkout fetched it, at ${new_base}." \
  "Base revision: ${new_base} (HEAD is not the test merge commit"
settings=("GITHUB_SERVER_URL=file://${server}/")
expect "GITHUB_SERVER_URL with a trailing slash matches FETCH_HEAD" 0 \
  "Base revision: ${new_base} (HEAD is not the test merge commit"
printf "%s\tnot-for-merge\ttag 'blob-tag' of https://github.com/acme/pets.GIT\n%s\t\tbranch 'main' of ssh://git@ssh.github.com:443/acme/pets.GIT\n%s\t\t'refs/pull/2/head' of https://u:p@s@github.com/acme/pets.git\n" \
  "$(git rev-parse "${new_base}:${SPEC_PATH}")" "${new_base}" "${updated}" > .git/FETCH_HEAD
settings=("GITHUB_SERVER_URL=https://github.com/" "GIT_TERMINAL_PROMPT=0")
git remote set-url origin "https://u:p@s@127.0.0.1:1/acme/pets.git"
expect "ssh.github.com:443 and non-commit tags in FETCH_HEAD work" 0 \
  "Base revision: ${new_base} (HEAD is not the test merge commit"
git remote set-url origin "file://${base_repo}"
settings=(TESTED=1)
pr_base="${new_base}"
printf "%s\t\tbranch 'main' of file://%s\n%s\t\t'refs/pull/2/head' of file://%s\n" \
  "${old_base}" "${server}/acme/pets" "${updated}" "${server}/acme/pets" > .git/FETCH_HEAD
expect "a base branch in FETCH_HEAD older than base.sha is not used" 1 "could not read the base branch main"
online

pr_base_ref=deleted
expect "a base branch that does not exist" 1 "could not read the base branch deleted" "deleted or renamed" "Set base-ref"

clone 0 "${updated}" "${fork_repo}"
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
event pull_request "${updated_merge}"
pr 2 "${updated}"
offline
expect "a fork's base branch in FETCH_HEAD is not used" 1 "could not read the base branch main"
online

clone 0 refs/heads/other
event pull_request "${topic_merge}"
pr 2 "${updated}"
expect "HEAD without the pull request" 0 "::warning::HEAD does not contain the head of pull request #2"
clone 2 "${renamed}"
pr_base="${new_base}"
spec_path="api specs/renamed.json"
expect "HEAD perhaps without the pull request" 0 "::warning::HEAD may not contain the head of pull request #2"

clone 0 "${late}"
event pull_request "${topic_merge}"
pr 7 "${late}"
pr_base_ref=release
expect "a pull request that was merged meanwhile" 3 "Base revision: ${old_base} (HEAD is not the test merge commit" "merged HEAD)"
pr_base="${release_before}"
expect "the same, with the newest base.sha" 3 "Base revision: ${old_base} (HEAD is not the test merge commit"
pr_base="${new_base}"
expect "merged into a branch that does not contain base.sha" 1 "already part of the base branch release"

clone 1 "${late_merge}"
event pull_request "${topic_merge}"
pr 7 "${late}"
pr_base_ref=release pr_merged=true pr_merge_sha="${late_merge}" pr_commits=2
expect "closed after a merge commit when GITHUB_SHA differs" 3 \
  "Base revision: ${release_before} (HEAD is the commit that merged pull request #7"
clone 0 "${late_merge}"
event pull_request "${topic_merge}"
pr 7 "${late}"
pr_base_ref=release
expect "merge commit checked out after the pull request merged" 3 \
  "Base revision: ${release_before} (HEAD is not the test merge commit" "merged HEAD)"
clone 1 "${late_merge}"
event pull_request "${topic_merge}"
pr 7 "${late}"
pr_base="${late_merge}"
pr_base_ref=release
expect "merge commit checked out at depth 1 after the base branch moved on" 1 \
  "too shallow" "${DEPTH_ADVICE}"
clone 0 refs/heads/release
event pull_request "${topic_merge}"
pr 7 "${late}"
pr_base_ref=release pr_merged=true pr_merge_sha="${late_merge}" pr_commits=2
expect "a later commit on the base branch after a merge fails" 1 "already part of the base branch release"

clone 1 refs/heads/squashed
event pull_request "${squashed}"
pr 8 "${late}"
pr_base_ref=squashed pr_merged=true pr_merge_sha="${squashed}" pr_commits=1
expect "closed after one commit was squashed" 3 "Base revision: ${old_base} (HEAD is the commit that merged pull request #8"
clone 0 refs/heads/squashed
pr_commits=2
expect "closed after several commits: squashed or rebased is unknown" 1 "already part of the base branch squashed"

clone 0 "${crossed}"
event pull_request "${crossed_merge}"
pr 5 "${crossed}"
pr_base_ref=cross
expect "criss-cross history without the test merge" 1 "more than one merge base"

clone 0 "${unrelated}"
event pull_request "${topic_merge}"
pr 6 "${unrelated}"
expect "no common history" 1 "no common history"

clone 0 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
pr_base_ref="${hostile}"
expect "a hostile branch name in a full clone" 0 "Base revision: ${old_base} (HEAD is not the test merge commit"
clone 2 "${topic}"
expect "a hostile branch name that is fetched" 0 "Base revision: ${old_base} (HEAD is not the test merge commit"
holds "a hostile branch name is not run" test ! -e pwned

clone 0 "${old_base}"
event pull_request "${new_base}"
pr 1 "${old_base}"
expect "a pull request that is already merged is not compared with itself" 1 "already part of the base branch main"

clone 0 "${topic}"
event pull_request "${topic_merge}"
pr 1 "main; touch pwned"
expect "a head.sha that is not a SHA" 1 "pull_request.head.sha is not a commit SHA"
pr 1 "${topic}"
pr_base_ref="main..x"
expect "a base branch that is not a branch name" 1 "pull_request.base.ref is not a branch name"

# --- pull_request_target: GITHUB_SHA is a commit of the base repository -------------

clone 0 refs/heads/main
event pull_request_target "${new_base}"
pr 1 "${topic}"
expect "pull_request_target with the default checkout" 1 "pull_request_target checks out the base branch"

clone 0 "${late_merge}"
event pull_request_target "${late_merge}"
pr 7 "${late}"
pr_base_ref=release
expect "pull_request_target default checkout when base tip merged the same head" 1 \
  "pull_request_target checks out the base branch"

clone 0 "${topic}"
event pull_request_target "${new_base}"
pr 1 "${topic}"
expect "pull_request_target with the pull request head" 0 "Base revision: ${old_base} (HEAD is not the test merge commit"

clone 1 refs/pull/1/merge
expect "pull_request_target with the test merge at depth 1" 0 "Base revision: ${new_base} (HEAD is the test merge commit"

# --- Other events -------------------------------------------------------------------

clone 0 refs/heads/main
event push "${new_base}"
before="${old_base}"
expect "push: the commit before it" 3 "Base revision: ${old_base} (the commit before the push)"

before="${ZERO}"
expect "push of a new branch: skipped" 0 "skipping the breaking-change check"
holds "push of a new branch: no outputs" test ! -s "${dest}/output"

before="not-a-sha"
expect "push: a 'before' that is not a SHA" 1 "'before' is not a commit SHA"

clone 1 refs/heads/main
before="${old_base}"
expect "push at depth 1" 1 "is not in the local history" "${DEPTH_ADVICE}"

clone 0 refs/pull/1/merge
event merge_group "${topic_merge}"
group_base="${new_base}"
expect "merge_group: its base commit" 0 "Base revision: ${new_base} (the commit that the merge group is built on)"

event workflow_dispatch "${topic_merge}"
expect "an event without a base" 1 "base-ref is required"
input=refs/remotes/origin/main
expect "an event without a base, but with base-ref" 0 "Base revision: ${new_base} (the base-ref input)"

# --- The repository ------------------------------------------------------------------

clone 0 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
settings=(GIT_TEST_ASSUME_DIFFERENT_OWNER=1)
expect "a repository of another user" 1 "another user owns it" "safe.directory"
settings=(TESTED=1)

git init -q --bare layout
mkdir -p partial/sub
echo "ref: refs/heads/main" > partial/HEAD
echo "../layout" > partial/commondir
cd layout
expect "only the repository that contains the checkout is used" 1 "layout of a Git repository"
cd ../partial/sub
expect "the same from a directory further down" 1 "layout of a Git repository"
cd "${work}"
ln -s layout linked_layout
cd linked_layout
expect "the same through a symbolic link" 1 "layout of a Git repository"
cd "${work}"
mkdir -p sym_layout
ln -s missing sym_layout/HEAD
ln -s missing sym_layout/commondir
cd sym_layout
expect "the same with symbolic links" 1 "layout of a Git repository"
cd "${work}"
mkdir -p plain
cd plain
expect "a plain subdirectory works" 0 "Base revision: ${old_base}"
cd "${work}"

mkdir -p "${dest}/outside" "${dest}/outside-##[warning]spoofed"
cd "${dest}/outside"
expect "outside a Git repository" 1 "not inside a Git repository"
cd "${dest}/outside-##[warning]spoofed"
expect "runner commands in paths are neutralized" 1 "not inside a Git repository"
holds "no runner command in output" not_in_log "##[warning]"

mkdir -p "${work}/trailing"$'\n' "${work}/line"$'\n::warning::injected'
cd "${work}/trailing"$'\n'
expect "working-directory with a trailing newline" 1 "working-directory path contains a control character"
cd "${work}/line"$'\n::warning::injected'
expect "working-directory with an embedded newline" 1 "working-directory path contains a control character"
holds "the working-directory path is not printed" not_in_log "injected"
cd "${work}"

spec_path=$'api/openapi.json\n::warning::injected'
expect "spec path with a control character" 1 "spec path contains a control character"
holds "the spec path is not printed" not_in_log "injected"
spec_path="${SPEC_PATH}"

input=$'HEAD\n::warning::injected'
expect "base-ref with a control character" 1 "base-ref contains a control character"
holds "base-ref is not printed" not_in_log "injected"
input="${old_base}"
pr_number="../bad"
expect "pull_request.number validated with base-ref" 1 "pull_request.number is not a number"
pr 1 "${topic}"
input=""

rm -rf "${dest}"/vimanam-breaking-check.*
spec_path=missing.json
expect "failed run cleans up temporary report directory" 1 "vimanam diff failed"
holds "no temporary report directory left behind on failure" no_temp_reports
spec_path="${SPEC_PATH}"

# Every Git process gets the setting, next to those of the workflow, but no token.
mkdir -p "${dest}/bin"
# shellcheck disable=SC2016 # not expanded on purpose
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "git: $(git config safe.bareRepository) $(git config my.setting) ${GH_TOKEN-no token}"' \
  'exit 9' > "${dest}/bin/vimanam"
chmod +x "${dest}/bin/vimanam"
settings=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=my.setting GIT_CONFIG_VALUE_0=kept GH_TOKEN=test "PATH=${dest}/bin:${PATH}")
expect "the environment of vimanam and Git" 1 "git: explicit kept no token"

if [ "${failures}" -gt 0 ]; then
  echo "::error::${failures} base revision test(s) failed"
  exit 1
fi
