#!/usr/bin/env bash
# Install a prebuilt vimanam release binary onto PATH (via GITHUB_PATH).
#
# Every archive is checked against its release SHA-256 sidecar. Releases that
# publish GitHub build-provenance attestations (v2.5.0 and later) must also pass
# `gh attestation verify`, pinned to the release workflow and the release tag.
# The attestation is required for those versions and is never replaced by the
# checksum on failure: a replaced asset also gets a replaced checksum.
#
# Inputs (environment): VERSION, VERIFY_ATTESTATION (true|false), GH_TOKEN,
# RUNNER_OS, RUNNER_ARCH, GITHUB_PATH, RUNNER_TEMP (optional).
set -euo pipefail

readonly REPO="noemaforge/vimanam"
readonly WORKFLOW="${REPO}/.github/workflows/release.yml"
# First release whose archives carry build-provenance attestations.
readonly ATTESTED_FROM="2.5.0"

has_control_chars() {
  local LC_ALL=C
  case "$1" in
    *[[:cntrl:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

fail() {
  local LC_ALL=C text="$*"
  if [[ "${text}" == *[[:cntrl:]]* ]]; then
    text="$(printf '%s' "${text}" | LC_ALL=C tr '[:cntrl:]' '?')"
  fi
  while [[ "${text}" == *"##["* ]]; do
    text="${text%%"##["*}## [${text#*"##["}"
  done
  echo "::error::${text}"
  exit 1
}

VERSION="${VERSION:-}"
VERIFY_ATTESTATION="${VERIFY_ATTESTATION:-true}"

case "${VERIFY_ATTESTATION}" in
  true | false) ;;
  *) fail "verify-attestation must be 'true' or 'false' (got '${VERIFY_ATTESTATION}')" ;;
esac

# Exact release tags only: 'latest' or a branch name would make the download
# (and therefore the checksum) mean something different on every run.
if [[ ! "${VERSION}" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  fail "version must be an exact release tag such as v2.5.0 (got '${VERSION}')"
fi
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
patch="${BASH_REMATCH[3]}"
version_number=$((major * 1000000 + minor * 1000 + patch))
IFS=. read -r a_major a_minor a_patch <<< "${ATTESTED_FROM}"
attested_number=$((a_major * 1000000 + a_minor * 1000 + a_patch))

case "${RUNNER_OS:-}-${RUNNER_ARCH:-}" in
  Linux-X64) triple=x86_64-unknown-linux-gnu; ext=tar.xz ;;
  Linux-ARM64) triple=aarch64-unknown-linux-gnu; ext=tar.xz ;;
  macOS-ARM64) triple=aarch64-apple-darwin; ext=tar.xz ;;
  macOS-X64) triple=x86_64-apple-darwin; ext=tar.xz ;;
  Windows-X64) triple=x86_64-pc-windows-msvc; ext=zip ;;
  *) fail "vimanam has no prebuilt binary for ${RUNNER_OS:-?}/${RUNNER_ARCH:-?}" ;;
esac

archive="vimanam-${triple}.${ext}"
# RUNNER_TEMP is a Windows path under Git Bash, where mktemp cannot use it.
if [ -n "${RUNNER_TEMP:-}" ] && [ "${RUNNER_OS:-}" != "Windows" ]; then
  if has_control_chars "${RUNNER_TEMP}"; then
    fail "temporary directory path contains a control character"
  fi
  tmp="$(mktemp -d "${RUNNER_TEMP}/vimanam-install.XXXXXX")"
else
  if [ -n "${TMPDIR:-}" ] && has_control_chars "${TMPDIR}"; then
    fail "temporary directory path contains a control character"
  fi
  tmp="$(mktemp -d)"
fi
if has_control_chars "${tmp}"; then
  rm -rf "${tmp}"
  fail "temporary directory path contains a control character"
fi
echo "Downloading ${archive} @ ${VERSION}"
gh release download "${VERSION}" --repo "${REPO}" \
  --pattern "${archive}" --pattern "${archive}.sha256" --dir "${tmp}"
cd "${tmp}"

# Sidecar format is "<hash> *<file>"; the first field is the hash.
expected="$(awk '{print $1}' "${archive}.sha256")"
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "${archive}" | awk '{print $1}')"
else
  actual="$(shasum -a 256 "${archive}" | awk '{print $1}')"
fi
if [ "${expected}" != "${actual}" ]; then
  fail "checksum mismatch for ${archive} (expected ${expected}, got ${actual})"
fi
echo "Checksum verified."

if [ "${VERIFY_ATTESTATION}" = "true" ] && [ "${version_number}" -ge "${attested_number}" ]; then
  gh attestation verify "${archive}" --repo "${REPO}" \
    --signer-workflow "${WORKFLOW}" --source-ref "refs/tags/${VERSION}"
  echo "Build-provenance attestation verified."
elif [ "${VERIFY_ATTESTATION}" = "true" ]; then
  echo "::warning::vimanam ${VERSION} predates build-provenance attestations; only the SHA-256 checksum was verified. Use v${ATTESTED_FROM} or later for attestation verification."
else
  echo "::warning::verify-attestation is false; only the SHA-256 checksum was verified."
fi

# Extract. dist nests the files under a vimanam-<triple>/ directory, so locate the binary.
# Windows runner images do not always have unzip. Windows' own tar reads zip files,
# but Git Bash finds GNU tar first, which does not. Fall back to unzip where tar.exe
# is missing.
if [ "${ext}" = "zip" ]; then
  win_tar=""
  sysroot="${SYSTEMROOT:-${SystemRoot:-}}"
  if [ -n "${sysroot}" ] && command -v cygpath >/dev/null 2>&1; then
    win_tar="$(cygpath -u "${sysroot}")/System32/tar.exe"
  fi
  if [ -n "${win_tar}" ] && [ -x "${win_tar}" ]; then
    "${win_tar}" -xf "${archive}"
  elif command -v unzip >/dev/null 2>&1; then
    unzip -q "${archive}"
  else
    fail "neither System32\\tar.exe nor unzip is available to extract ${archive}"
  fi
else
  tar -xf "${archive}"
fi
bin="$(find . -type f \( -name vimanam -o -name vimanam.exe \) | head -n 1)"
if [ -z "${bin}" ]; then
  fail "vimanam binary not found inside ${archive}"
fi
bin_name="$(basename "${bin}")"
bindir="${tmp}/.bin"
mkdir -p "${bindir}"
mv "${bin}" "${bindir}/"
chmod +x "${bindir}/${bin_name}"

# The binary must report the version that was verified.
reported="$("${bindir}/${bin_name}" --version)"
if [ "${reported}" != "vimanam ${VERSION#v}" ]; then
  fail "installed binary reports '${reported}', expected 'vimanam ${VERSION#v}'"
fi

# Git Bash on Windows needs the Windows form of the path for GITHUB_PATH.
path_entry="${bindir}"
if command -v cygpath >/dev/null 2>&1; then
  path_entry="$(cygpath -w "${bindir}")"
fi
echo "${path_entry}" >> "${GITHUB_PATH:?GITHUB_PATH is not set}"
echo "Installed ${reported} to ${bindir}"
