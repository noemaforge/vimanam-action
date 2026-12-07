#!/usr/bin/env bash
# `docs` mode: render Markdown (or any other output vimanam writes) from one spec.
#
# Inputs (environment): SPEC, OUTPUT, DETAIL, GROUP_BY, PROTO_PATH (one import
# root per line, protobuf only), ARGS (legacy), EXTRA_ARGS (one argument per line).
set -euo pipefail

: "${SPEC:?spec is required}"
OUTPUT="${OUTPUT:-}"
DETAIL="${DETAIL:-}"
GROUP_BY="${GROUP_BY:-}"
PROTO_PATH="${PROTO_PATH:-}"
ARGS="${ARGS:-}"
EXTRA_ARGS="${EXTRA_ARGS:-}"

args=()
if [ -n "${OUTPUT}" ]; then args+=(-o "${OUTPUT}"); fi
if [ -n "${DETAIL}" ]; then args+=(--detail "${DETAIL}"); fi
if [ -n "${GROUP_BY}" ]; then args+=(--group-by "${GROUP_BY}"); fi

# Import roots (-I) are a top-level option of the docs command.
while IFS= read -r line; do
  line="${line%$'\r'}"
  if [ -n "${line//[[:space:]]/}" ]; then
    args+=(-I "${line}")
  fi
done <<< "${PROTO_PATH}"

# Legacy `args` input: split on whitespace only. No quoting, and no globbing
# (`read -a` never expands patterns). Use `extra-args` for arguments with spaces.
if [ -n "${ARGS// /}" ]; then
  read -r -d '' -a legacy <<< "${ARGS}" || true
  args+=(${legacy[@]+"${legacy[@]}"})
fi

# `extra-args`: one argument per line, passed through unchanged.
while IFS= read -r line; do
  line="${line%$'\r'}"
  if [ -n "${line//[[:space:]]/}" ]; then
    args+=("${line}")
  fi
done <<< "${EXTRA_ARGS}"

vimanam "${SPEC}" ${args[@]+"${args[@]}"}
