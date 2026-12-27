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
}

# pr NUMBER HEAD: pull request values, with a base.sha from before the base moved on
pr() {
  pr_number="$1" pr_head="$2" pr_base="${old_base}" pr_base_ref=main
}

run() {
  status=0
  : > "${dest}/output"
  env GITHUB_EVENT_NAME="${name}" GITHUB_SHA="${sha}" GITHUB_REPOSITORY=Acme/pets \
    GITHUB_SERVER_URL="file://${dest}/web" GITHUB_OUTPUT="${dest}/output" GITHUB_STEP_SUMMARY= \
    RUNNER_TEMP="${dest}" SPEC="${spec_path}" BASE_REF="${input}" PR_NUMBER="${pr_number}" \
    PR_HEAD_SHA="${pr_head}" PR_BASE_SHA="${pr_base}" PR_BASE_REF="${pr_base_ref}" \
    EVENT_BEFORE="${before}" MERGE_GROUP_BASE_SHA="${group_base}" \
    bash "${check}" > "${log}" 2>&1 || status=$?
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

# GITHUB_SERVER_URL in `run` is this link, so a fetch from the base repository's own
# URL can be told from a fetch from origin. The repository name differs in case.
mkdir -p "${dest}/web"
ln -s "${server}/acme" "${dest}/web/Acme"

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
git remote set-url origin "file://${dest}/gone/acme/pets"
expect "test merge at depth 1 that cannot be fetched" 1 "too shallow" "${DEPTH_ADVICE}"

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

clone 1 "${topic}"
event pull_request "${topic_merge}"
pr 1 "${topic}"
expect "pull request head at depth 1" 1 "too shallow" "${DEPTH_ADVICE}"

clone 3 "${hidden}"
event pull_request "${topic_merge}"
pr 3 "${hidden}"
holds "the shallow clone does see an old common commit" git merge-base --is-ancestor "${old_base}" HEAD
expect "a shallow clone that hides the right merge base" 1 "too shallow" "${DEPTH_ADVICE}"

clone 0 "${hidden}"
expect "the same pull request with its full history" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"

git -C "${seed}" push -q "${fork_repo}" "${updated}:refs/heads/updated"
clone 0 "${updated}" "${fork_repo}"
event pull_request "${updated_merge}"
pr 2 "${updated}"
expect "a fork's own, older main is not the base branch" 0 "Base revision: ${new_base} (HEAD is not the test merge commit"
holds "a full clone stays full" test "$(git rev-parse --is-shallow-repository)" = false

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
expect "pull_request_target with the default checkout" 1 "pull_request_target checks out the base repository's own branch"

clone 0 "${topic}"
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

if [ "${failures}" -gt 0 ]; then
  echo "::error::${failures} base revision test(s) failed"
  exit 1
fi
