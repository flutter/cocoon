#!/usr/bin/env bash
# Copyright 2026 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO_ROOT}/cloud_build/verify_provenance.sh"

bash -n "${SCRIPT}"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    fail "${msg} (expected='${expected}', actual='${actual}')"
  fi
}

# Set up an isolated stubbed PATH for a test case and run verify_provenance.sh.
# Sets LAST_RC, LAST_OUT, LAST_ERR, LAST_EVENTS, LAST_TMP_LEFT, LAST_VERIFIER_ARGS.
run_case() {
  local name="$1"
  local mode="$2"
  local payload="$3"
  local include_jq="$4"
  local pass_arg="${5:-yes}"
  local c="${TEST_ROOT}/${name}"

  mkdir -p "${c}/bin" "${c}/tmp"
  for cmd in bash cat rm mktemp; do
    ln -s "$(command -v "${cmd}")" "${c}/bin/${cmd}"
  done
  if [[ "${include_jq}" == "yes" ]]; then
    ln -s "$(command -v jq)" "${c}/bin/jq"
  fi

  cat > "${c}/bin/chmod" <<EOF
#!/usr/bin/env bash
echo "chmod" >> "${c}/log"
exec "$(command -v chmod)" "\$@"
EOF

  cat > "${c}/bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl" >> "${c}/log"
printf '%s\n' "\$*" > "${c}/curl_args"
if [[ "${mode}" == "curl_fail" ]]; then
  exit 22
fi
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "-o" ]]; then
    out="\$2"
    shift 2
  else
    shift
  fi
done
cat > "\${out}" <<'VERIFIER'
#!/usr/bin/env bash
echo "verifier" >> "${c}/log"
printf '[%s] ' "\$@" > "${c}/verifier_args"
VERIFIER
EOF

  cat > "${c}/bin/sha256sum" <<EOF
#!/usr/bin/env bash
cat > "${c}/sha_stdin"
echo "sha" >> "${c}/log"
if [[ "${mode}" == "sha_fail" ]]; then
  exit 1
fi
echo "OK"
EOF

  cat > "${c}/bin/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt:\$1" >> "${c}/log"
if [[ "${mode}" == "apt_fail" ]]; then
  exit 100
fi
if [[ "\$1" == "install" ]]; then
  "$(command -v ln)" -sf "$(command -v jq)" "${c}/bin/jq"
fi
EOF

  chmod +x "${c}/bin/chmod" "${c}/bin/curl" "${c}/bin/sha256sum" "${c}/bin/apt-get"
  printf '%s' "${payload}" > "${c}/p.json"

  LAST_RC=0
  if [[ "${pass_arg}" == "yes" ]]; then
    env -i PATH="${c}/bin" TMPDIR="${c}/tmp" bash "${SCRIPT}" "${c}/p.json" \
      >"${c}/out" 2>"${c}/err" || LAST_RC=$?
  else
    env -i PATH="${c}/bin" TMPDIR="${c}/tmp" bash "${SCRIPT}" \
      >"${c}/out" 2>"${c}/err" || LAST_RC=$?
  fi

  LAST_OUT="$(cat "${c}/out")"
  LAST_ERR="$(cat "${c}/err")"
  if [[ -f "${c}/log" ]]; then
    LAST_EVENTS="$(tr '\n' ',' < "${c}/log")"
  else
    LAST_EVENTS=""
  fi
  LAST_TMP_LEFT="$(ls -A "${c}/tmp" | wc -l | tr -d ' ')"
  LAST_VERIFIER_ARGS="$(cat "${c}/verifier_args" 2>/dev/null || true)"
  LAST_CURL_ARGS="$(cat "${c}/curl_args" 2>/dev/null || true)"
}

VALID_DIGEST="us-docker.pkg.dev/flutter-dashboard/appengine/default@sha256:$(printf '%064d' 1)"
VALID_JSON="{\"image_summary\":{\"fully_qualified_digest\":\"${VALID_DIGEST}\"}}"

# 1. Missing argument prints usage and exits 1.
run_case no_arg ok "${VALID_JSON}" yes no
assert_eq "1" "${LAST_RC}" "no_arg should exit 1"
if [[ "${LAST_ERR}" != *"Usage:"* ]]; then
  fail "no_arg should print Usage to stderr, got: ${LAST_ERR}"
fi
assert_eq "" "${LAST_EVENTS}" "no_arg should not invoke external commands"
assert_eq "0" "${LAST_TMP_LEFT}" "no_arg should leave no temp dirs"

# 2. Valid provenance and checksum runs verifier with expected args and cleans up.
run_case ok ok "${VALID_JSON}" yes
assert_eq "0" "${LAST_RC}" "ok should exit 0 (stderr: ${LAST_ERR})"
assert_eq "curl,sha,chmod,verifier," "${LAST_EVENTS}" "ok event sequence"
assert_eq "0" "${LAST_TMP_LEFT}" "ok should clean up TMPDIR"
if [[ "${LAST_CURL_ARGS}" != *"--proto =https"* || "${LAST_CURL_ARGS}" != *"--tlsv1.2"* ]]; then
  fail "ok curl should enforce HTTPS/TLS1.2, got: ${LAST_CURL_ARGS}"
fi
expected_args="[verify-image] [${VALID_DIGEST}] [--source-uri] [github.com/flutter/cocoon] [--builder-id=https://cloudbuild.googleapis.com/GoogleHostedWorker] [--provenance-path] [${TEST_ROOT}/ok/p.json] "
assert_eq "${expected_args}" "${LAST_VERIFIER_ARGS}" "ok verifier args"

# 3. Checksum mismatch aborts before chmod and verifier execution, cleaning up TMPDIR.
run_case sha_fail sha_fail "${VALID_JSON}" yes
assert_eq "1" "${LAST_RC}" "sha_fail should exit 1"
assert_eq "curl,sha," "${LAST_EVENTS}" "sha_fail must not chmod or run verifier"
assert_eq "0" "${LAST_TMP_LEFT}" "sha_fail should clean up TMPDIR"

# 4. curl download failure aborts with curl exit code and cleans up TMPDIR.
run_case curl_fail curl_fail "${VALID_JSON}" yes
assert_eq "22" "${LAST_RC}" "curl_fail should exit 22"
assert_eq "curl," "${LAST_EVENTS}" "curl_fail must not run sha256sum or verifier"
assert_eq "0" "${LAST_TMP_LEFT}" "curl_fail should clean up TMPDIR"

# 5. apt-get update failure exits immediately with 100 before curl or jq.
run_case apt_fail apt_fail "${VALID_JSON}" no
assert_eq "100" "${LAST_RC}" "apt_fail should exit 100"
assert_eq "apt:update," "${LAST_EVENTS}" "apt_fail must stop after apt-get update"
assert_eq "0" "${LAST_TMP_LEFT}" "apt_fail should leave no temp dirs"

# 6. Missing jq is installed via apt-get update + install and verification succeeds.
run_case apt_ok ok "${VALID_JSON}" no
assert_eq "0" "${LAST_RC}" "apt_ok should exit 0 (stderr: ${LAST_ERR})"
assert_eq "apt:update,apt:install,curl,sha,chmod,verifier," "${LAST_EVENTS}" "apt_ok event sequence"
assert_eq "0" "${LAST_TMP_LEFT}" "apt_ok should clean up TMPDIR"

# 7. Invalid, missing, or flag-shaped digests fail before curl or verifier.
for pair in \
  'empty_obj:{}' \
  'null_val:{"image_summary":{"fully_qualified_digest":null}}' \
  'empty_str:{"image_summary":{"fully_qualified_digest":""}}' \
  'zero_bytes:' \
  'flag_help:{"image_summary":{"fully_qualified_digest":"--help"}}'; do
  name="${pair%%:*}"
  body="${pair#*:}"
  run_case "bad_${name}" ok "${body}" yes
  assert_eq "1" "${LAST_RC}" "bad_${name} should exit 1"
  assert_eq "" "${LAST_EVENTS}" "bad_${name} must not run curl or verifier"
  assert_eq "0" "${LAST_TMP_LEFT}" "bad_${name} should leave no temp dirs"
done

echo "All verify_provenance.sh tests passed."
