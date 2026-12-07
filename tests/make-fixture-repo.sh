#!/usr/bin/env bash
# Build a throwaway Git repository with two commits: a base revision and a head
# revision that contains breaking changes in all three supported formats.
# Prints the base commit SHA on stdout.
#
# Usage: tests/make-fixture-repo.sh DEST
set -euo pipefail

dest="${1:?usage: make-fixture-repo.sh DEST}"
here="$(cd "$(dirname "$0")" && pwd)"

rm -rf "${dest}"
mkdir -p "${dest}"
cd "${dest}"
git init -q -b main
# Throwaway repository only: this is not the user's config and no real commits are made.
git config user.name "vimanam-action fixtures"
git config user.email "fixtures@example.invalid"
git config commit.gpgsign false

place() {
  mkdir -p api proto
  cp "${here}/fixtures/$1/openapi.json" api/openapi.json
  cp "${here}/fixtures/$1/pets.proto" proto/pets.proto
  cp "${here}/fixtures/$1/schema.graphql" api/schema.graphql
}

place base
git add -A
git commit -q -m "base revision"
base="$(git rev-parse HEAD)"

place head
git add -A
git commit -q -m "head revision"

echo "${base}"
