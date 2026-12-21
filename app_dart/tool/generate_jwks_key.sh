#!/usr/bin/env bash
# Copyright 2026 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -euo pipefail

PROJECT="flutter-dashboard"
LOCATION="global"
KEYRING="cocoon-jwks"
KEY="pluggable-ci"
CREATE=0

ERR_FILE="$(mktemp)"
trap 'rm -f "$ERR_FILE"' EXIT

usage() {
  cat <<'EOF'
Provisions or rotates an ECDSA P-384 (EC_SIGN_P384_SHA384 / ES384) asymmetric
signing key version in Google Cloud KMS for Cocoon Pluggable CI JWKS.

Private keys are generated and stored exclusively inside Google Cloud KMS.
All ENABLED EC_SIGN_P384_SHA384 versions of the CryptoKey are served by
GET /api/v1/jwks.

Usage:
  app_dart/tool/generate_jwks_key.sh [options]

Options:
  --create              Create the Cloud KMS keyring/key (if missing), update
                        an existing EC_SIGN_ED25519 key's default algorithm to
                        ec-sign-p384-sha384, and create a new ES384 key version
                        via gcloud. Without this flag, runs in dry-run mode and
                        prints the commands.
  --project <id>        GCP project ID (default: flutter-dashboard).
  --location <loc>      Cloud KMS location (default: global).
  --keyring <name>      Cloud KMS key ring ID (default: cocoon-jwks).
  --key <name>          Cloud KMS CryptoKey ID (default: pluggable-ci).
  -h, --help            Show this help message.

Examples:
  # Preview gcloud kms commands (dry-run):
  ./app_dart/tool/generate_jwks_key.sh

  # Provision or rotate a key version in prod:
  ./app_dart/tool/generate_jwks_key.sh --create

  # Provision or rotate a key version in dev:
  ./app_dart/tool/generate_jwks_key.sh --create --project flutter-dashboard-dev
EOF
}

validate_id() {
  local label="$1"
  local value="$2"
  if [[ ! "$value" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "Invalid $label: \"$value\" (must match ^[A-Za-z0-9_-]+$)." >&2
    exit 64
  fi
}

require_value() {
  local flag="$1"
  if [[ "$2" -lt 2 ]]; then
    echo "Missing value for $flag." >&2
    usage >&2
    exit 64
  fi
}

print_remediation_hint() {
  local err="$1"
  if [[ "$err" == *PERMISSION_DENIED* || "$err" == *"does not have permission"* ]]; then
    echo "Your account lacks Cloud KMS admin permissions (roles/cloudkms.admin) on project $PROJECT." >&2
    if [[ "$PROJECT" == "flutter-dashboard" ]]; then
      echo "For flutter-dashboard, request temporary write access to flutter-infra-gcp-writers via go/grants (or use --project flutter-dashboard-dev for dev)." >&2
    fi
    return
  fi
  if [[ "$err" == *"API has not been used"* || "$err" == *"is disabled"* ]]; then
    echo "Enable the Cloud KMS API first:" >&2
    echo "  gcloud services enable cloudkms.googleapis.com --project=$PROJECT" >&2
    return
  fi
  if [[ "$err" == *Reauthentication* || "$err" == *"auth login"* || "$err" == *UNAUTHENTICATED* || "$err" == *"do not currently have an active account"* ]]; then
    echo "Run \`gcloud auth login\` to authenticate and try again." >&2
  fi
}

is_not_found() {
  local err="$1"
  [[ "$err" == *NOT_FOUND* || "$err" == *"not found"* ]]
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --create)
      CREATE=1
      shift
      ;;
    --project)
      require_value "$1" "$#"
      PROJECT="$2"
      shift 2
      ;;
    --project=*)
      PROJECT="${1#*=}"
      shift
      ;;
    --location)
      require_value "$1" "$#"
      LOCATION="$2"
      shift 2
      ;;
    --location=*)
      LOCATION="${1#*=}"
      shift
      ;;
    --keyring)
      require_value "$1" "$#"
      KEYRING="$2"
      shift 2
      ;;
    --keyring=*)
      KEYRING="${1#*=}"
      shift
      ;;
    --key)
      require_value "$1" "$#"
      KEY="$2"
      shift 2
      ;;
    --key=*)
      KEY="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 64
      ;;
  esac
done

validate_id "project" "$PROJECT"
validate_id "location" "$LOCATION"
validate_id "keyring" "$KEYRING"
validate_id "key" "$KEY"

CRYPTO_KEY_NAME="projects/$PROJECT/locations/$LOCATION/keyRings/$KEYRING/cryptoKeys/$KEY"

if [[ "$CREATE" -eq 0 ]]; then
  cat <<EOF
Dry-run for Cloud KMS CryptoKey: $CRYPTO_KEY_NAME

Commands that will be run with --create:
  1. gcloud kms keyrings create $KEYRING --location=$LOCATION --project=$PROJECT
  2. gcloud kms keys create $KEY --keyring=$KEYRING --location=$LOCATION --project=$PROJECT \\
       --purpose=asymmetric-signing --default-algorithm=ec-sign-p384-sha384 \\
       --protection-level=software --skip-initial-version-creation
     (if $KEY already exists with EC_SIGN_ED25519, updates it via:
      gcloud kms keys update $KEY --keyring=$KEYRING --location=$LOCATION --project=$PROJECT \\
        --default-algorithm=ec-sign-p384-sha384)
  3. gcloud kms keys versions create --key=$KEY --keyring=$KEYRING --location=$LOCATION --project=$PROJECT
  4. gcloud kms keys versions get-public-key <version> --key=$KEY --keyring=$KEYRING --location=$LOCATION --project=$PROJECT

Next step (app_dart/config.yaml):
  jwksKmsKeyName: $CRYPTO_KEY_NAME

Tip: Re-run with \`--create --project $PROJECT\` to create a new ECDSA P-384 (ES384) key version in Cloud KMS.
EOF
  exit 0
fi

if ! command -v gcloud >/dev/null 2>&1; then
  echo "Could not find \`gcloud\` on PATH. Install Google Cloud SDK and try again." >&2
  exit 1
fi

echo "Connecting to Google Cloud KMS (project: $PROJECT, location: $LOCATION)..."
if ! gcloud kms keyrings list \
  --location="$LOCATION" \
  --project="$PROJECT" \
  --limit=1 \
  --format='value(name)' \
  --quiet >/dev/null 2>"$ERR_FILE"; then
  err="$(cat "$ERR_FILE")"
  echo "Failed to connect to Google Cloud KMS (project: $PROJECT): $err" >&2
  print_remediation_hint "$err"
  exit 1
fi

if gcloud kms keyrings describe "$KEYRING" \
  --location="$LOCATION" \
  --project="$PROJECT" \
  --format='value(name)' \
  --quiet >/dev/null 2>"$ERR_FILE"; then
  echo "  KeyRing \`$KEYRING\` already exists."
else
  err="$(cat "$ERR_FILE")"
  if ! is_not_found "$err"; then
    echo "Failed to check KeyRing \`$KEYRING\`: $err" >&2
    print_remediation_hint "$err"
    exit 1
  fi
  echo "  Creating KeyRing \`$KEYRING\`..."
  if ! gcloud kms keyrings create "$KEYRING" \
    --location="$LOCATION" \
    --project="$PROJECT" \
    --quiet >/dev/null 2>"$ERR_FILE"; then
    err="$(cat "$ERR_FILE")"
    echo "Failed to create KeyRing \`$KEYRING\`: $err" >&2
    print_remediation_hint "$err"
    exit 1
  fi
fi

if EXISTING_KEY_INFO="$(gcloud kms keys describe "$KEY" \
  --keyring="$KEYRING" \
  --location="$LOCATION" \
  --project="$PROJECT" \
  --format='csv[no-heading](purpose,versionTemplate.algorithm)' \
  --quiet 2>"$ERR_FILE")"; then
  EXISTING_KEY_INFO="${EXISTING_KEY_INFO//$'\r'/}"
  EXISTING_PURPOSE=""
  EXISTING_ALGORITHM=""
  IFS=, read -r EXISTING_PURPOSE EXISTING_ALGORITHM <<<"$EXISTING_KEY_INFO" || true
  if [[ "$EXISTING_PURPOSE" != "ASYMMETRIC_SIGN" ]]; then
    echo "Refusing to modify CryptoKey \`$KEY\` with purpose \`${EXISTING_PURPOSE:-unknown}\` (expected ASYMMETRIC_SIGN)." >&2
    exit 1
  fi
  if [[ "$EXISTING_ALGORITHM" == "EC_SIGN_P384_SHA384" ]]; then
    echo "  CryptoKey \`$KEY\` already exists (default algorithm: $EXISTING_ALGORITHM)."
  elif [[ "$EXISTING_ALGORITHM" == "EC_SIGN_ED25519" ]]; then
    echo "  CryptoKey \`$KEY\` already exists with default algorithm \`$EXISTING_ALGORITHM\`; updating to EC_SIGN_P384_SHA384..."
    if ! gcloud kms keys update "$KEY" \
      --keyring="$KEYRING" \
      --location="$LOCATION" \
      --project="$PROJECT" \
      --default-algorithm=ec-sign-p384-sha384 \
      --quiet >/dev/null 2>"$ERR_FILE"; then
      err="$(cat "$ERR_FILE")"
      echo "Failed to update CryptoKey \`$KEY\` default algorithm: $err" >&2
      print_remediation_hint "$err"
      exit 1
    fi
  else
    echo "Refusing to modify CryptoKey \`$KEY\` with unexpected default algorithm \`${EXISTING_ALGORITHM:-unknown}\` (expected EC_SIGN_P384_SHA384 or EC_SIGN_ED25519)." >&2
    exit 1
  fi
else
  err="$(cat "$ERR_FILE")"
  if ! is_not_found "$err"; then
    echo "Failed to check CryptoKey \`$KEY\`: $err" >&2
    print_remediation_hint "$err"
    exit 1
  fi
  echo "  Creating ECDSA P-384 (ES384) asymmetric signing CryptoKey \`$KEY\`..."
  if ! gcloud kms keys create "$KEY" \
    --keyring="$KEYRING" \
    --location="$LOCATION" \
    --project="$PROJECT" \
    --purpose=asymmetric-signing \
    --default-algorithm=ec-sign-p384-sha384 \
    --protection-level=software \
    --skip-initial-version-creation \
    --quiet >/dev/null 2>"$ERR_FILE"; then
    err="$(cat "$ERR_FILE")"
    echo "Failed to create CryptoKey \`$KEY\`: $err" >&2
    print_remediation_hint "$err"
    exit 1
  fi
fi

echo "  Creating new EC_SIGN_P384_SHA384 CryptoKeyVersion..."
if ! VERSION_NAME="$(gcloud kms keys versions create \
  --key="$KEY" \
  --keyring="$KEYRING" \
  --location="$LOCATION" \
  --project="$PROJECT" \
  --format='value(name)' \
  --quiet 2>"$ERR_FILE")"; then
  err="$(cat "$ERR_FILE")"
  echo "Failed to create CryptoKeyVersion: $err" >&2
  print_remediation_hint "$err"
  exit 1
fi
VERSION_NAME="${VERSION_NAME//$'\r'/}"
VERSION_ID="${VERSION_NAME##*/}"
echo "  Created version: $VERSION_NAME"

PUBLIC_PEM=""
for attempt in 1 2 3 4 5; do
  if PUBLIC_PEM="$(gcloud kms keys versions get-public-key "$VERSION_ID" \
    --key="$KEY" \
    --keyring="$KEYRING" \
    --location="$LOCATION" \
    --project="$PROJECT" \
    --quiet 2>"$ERR_FILE")" && [[ -n "$PUBLIC_PEM" ]]; then
    break
  fi
  err="$(cat "$ERR_FILE")"
  if [[ "$err" == *PENDING_GENERATION* ]]; then
    if [[ "$attempt" -lt 5 ]]; then
      sleep 1
      continue
    fi
    echo "Warning: Timed out waiting for key version \`$VERSION_ID\` generation." >&2
    PUBLIC_PEM=""
    break
  fi
  if [[ "$err" == *viewPublicKey* || "$err" == *PERMISSION_DENIED* ]]; then
    echo "Warning: Created \`$VERSION_NAME\`, but could not preview its public key because roles/cloudkms.admin does not include cloudkms.cryptoKeyVersions.viewPublicKey (Cloud KMS separation of duties)." >&2
    PUBLIC_PEM=""
    break
  fi
  echo "Failed to fetch public key for version \`$VERSION_ID\`: $err" >&2
  exit 1
done

echo ""
echo "Created Cloud KMS ECDSA P-384 (ES384) key version:"
echo "  CryptoKey:        $CRYPTO_KEY_NAME"
echo "  CryptoKeyVersion: $VERSION_NAME"

if [[ -n "$PUBLIC_PEM" ]]; then
  echo ""
  echo "Public key PEM (GET /api/v1/jwks serves this key as an ES384 JWK):"
  echo "$PUBLIC_PEM"
fi

cat <<EOF

Next step (app_dart/config.yaml):
  jwksKmsKeyName: $CRYPTO_KEY_NAME

Ensure the App Engine service account ($PROJECT@appspot.gserviceaccount.com)
has roles/cloudkms.viewer and roles/cloudkms.signerVerifier on $CRYPTO_KEY_NAME:
  gcloud kms keys add-iam-policy-binding $KEY \\
    --keyring=$KEYRING --location=$LOCATION --project=$PROJECT \\
    --member="serviceAccount:$PROJECT@appspot.gserviceaccount.com" \\
    --role="roles/cloudkms.signerVerifier"
  gcloud kms keys add-iam-policy-binding $KEY \\
    --keyring=$KEYRING --location=$LOCATION --project=$PROJECT \\
    --member="serviceAccount:$PROJECT@appspot.gserviceaccount.com" \\
    --role="roles/cloudkms.viewer"
EOF
