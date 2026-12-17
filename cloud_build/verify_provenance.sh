#!/usr/bin/env bash
# Copyright 2023 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -euo pipefail

# This script is used to verify provenance of our artifacts using slsa-verifier.
# If slsa-verifier is unable to ensure the provenance of the artifact is
# legitimate, then the script will exit with a non-zero exit code.
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <provenance-path>" >&2
  exit 1
fi

PROVENANCE_PATH="$1"
BUILDER_ID=https://cloudbuild.googleapis.com/GoogleHostedWorker
SOURCE_URI=github.com/flutter/cocoon
# Temporary archived pin (built with Go 1.23.2; offline GCB verification only).
# TODO: https://github.com/flutter/flutter/issues/198842 - migrate to slsa-framework/verifier.
SLSA_VERIFIER_VERSION=v2.7.1
SLSA_VERIFIER_SHA256=946dbec729094195e88ef78e1734324a27869f03e2c6bd2f61cbc06bd5350339
SLSA_VERIFIER_URL="https://github.com/slsa-framework/slsa-verifier/releases/download/${SLSA_VERIFIER_VERSION}/slsa-verifier-linux-amd64"

# Download the jq binary in order to obtain the artifact registry url from the
# docker image provenance.
if ! command -v jq >/dev/null 2>&1; then
  echo "Installing jq using apt-get..."
  apt-get update
  apt-get install -y --no-install-recommends jq
fi

FULLY_QUALIFIED_DIGEST=$(jq -r .image_summary.fully_qualified_digest "${PROVENANCE_PATH}")
if [[ ! "${FULLY_QUALIFIED_DIGEST}" =~ ^[^-[:space:]][^@[:space:]]*@sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: Invalid or missing .image_summary.fully_qualified_digest in ${PROVENANCE_PATH}" >&2
  exit 1
fi

# Download and verify the SHA-256 checksum of the pinned prebuilt slsa-verifier
# binary in order to validate the docker image provenance.
TMP_DIR=$(mktemp -d)
trap 'rm -rf "${TMP_DIR}"' EXIT
SLSA_VERIFIER_BIN="${TMP_DIR}/slsa-verifier"

echo "Downloading slsa-verifier ${SLSA_VERIFIER_VERSION}..."
curl --fail --silent --show-error --location \
  --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 120 \
  --retry 3 --retry-delay 2 --retry-connrefused \
  "${SLSA_VERIFIER_URL}" -o "${SLSA_VERIFIER_BIN}"

echo "Verifying slsa-verifier checksum..."
echo "${SLSA_VERIFIER_SHA256}  ${SLSA_VERIFIER_BIN}" | sha256sum --check -
chmod +x "${SLSA_VERIFIER_BIN}"

# This command uses slsa-verifier to ensure the provenance has the correct
# source location and builder.
# "source-uri" is the original location of the source code
# "builder-id" is where the artifact was built (Note: GoogleHostedWorker is
# a GCP Cloud Build instance)
#
# Note: jq is used in order to obtain the full artifact registry url from
# the provenance metadata.
echo "Verifying the provenance is valid and correct..."
echo "Checking for source-uri of ${SOURCE_URI}"
"${SLSA_VERIFIER_BIN}" verify-image "${FULLY_QUALIFIED_DIGEST}" \
  --source-uri "${SOURCE_URI}" \
  --builder-id="${BUILDER_ID}" \
  --provenance-path "${PROVENANCE_PATH}"
