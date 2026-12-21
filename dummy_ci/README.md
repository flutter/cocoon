# Dummy CI

`dummy_ci` is a standalone Dart web application implementing a Partner CI service conforming to [RFC 610.0002: Flutter Pluggable CI Design](https://github.com/flutter/rfc/blob/main/rfc/610.0002-flutter-pluggable-ci.md) (tracking `flutter/flutter#197798`).

It is hosted on Google Cloud Run in GCP project `flutter-dashboard-dev` (`us-central1`) and serves as:

1. End-to-end validation of Cocoon's Pluggable CI post-submit webhook, manual status reconciliation, and signed status callback workflows.
2. A self-contained Dart reference implementation of a Partner CI server.

## Local Development

Run the local development server with in-memory fakes (no GCP credentials required):

```bash
cd dummy_ci
dart pub get
PORT=8080 dart run tool/local_server.dart
```

Verify the server is running:

```bash
curl -i http://localhost:8080/
curl -i http://localhost:8080/healthz
curl -i http://localhost:8080/api/v1/jwks
```

Run checks and tests:

```bash
cd dummy_ci
dart format --set-exit-if-changed .
dart analyze --fatal-infos
dart test --test-randomize-ordering-seed=random --reporter expanded
```

## Cloud Run Deployment

### One-Time Service Account Setup

Create a dedicated least-privilege service account for `dummy-ci` (GCP service account IDs allow lowercase letters, digits, and hyphens):

```bash
gcloud iam service-accounts create dummy-ci \
  --project flutter-dashboard-dev \
  --display-name "Dummy CI Cloud Run Service Account"
```

### Native GitHub Continuous Deployment (Recommended)

Connect the `flutter/cocoon` repository (`main` branch) directly to Cloud Run in the Google Cloud Console:

- **Project:** `flutter-dashboard-dev`
- **Service name:** `dummy-ci`
- **Region:** `us-central1`
- **Authentication:** Allow unauthenticated invocations (endpoints perform application-level JWT/OIDC verification)
- **Service account:** `dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com`
- **Source:** Continuously deploy from a repository (`flutter/cocoon`, branch `^main$`)
- **Build type:** Dockerfile
- **Build context directory:** `/` (repository root, so `Dockerfile.dummy_ci` can copy shared path dependencies under `packages/`)
- **Dockerfile path:** `Dockerfile.dummy_ci`
- **Included files filter:** `dummy_ci/**`, `packages/cocoon_common/pubspec.yaml`, `packages/cocoon_common/lib/**`, `packages/cocoon_server/pubspec.yaml`, `packages/cocoon_server/lib/**`, `packages/cocoon_server_test/pubspec.yaml`, `Dockerfile.dummy_ci`, `Dockerfile.dummy_ci.dockerignore`

> Note: When switching an existing Cloud Run trigger from Dart buildpacks (`dummy_ci/`) to `Dockerfile.dummy_ci` at `/`, expect the merge commit's buildpacks build to fail (the previous revision stays live; buildpacks scoped to `dummy_ci/` cannot resolve `../packages/cocoon_server`). Update the trigger configuration after merge, then re-run it once (or use Manual Container Deployment below).

### Manual Container Deployment

Build from the repository root using `Dockerfile.dummy_ci` and deploy to Cloud Run (on a fresh project, create `cloud-run-source-deploy` first with `gcloud artifacts repositories create cloud-run-source-deploy --repository-format=docker --location=us-central1 --project=flutter-dashboard-dev`):

```bash
(
  set -euo pipefail
  cd "$(git rev-parse --show-toplevel)"
  IMAGE="us-central1-docker.pkg.dev/flutter-dashboard-dev/cloud-run-source-deploy/dummy-ci:$(git rev-parse --short HEAD)"
  CONFIG="$(mktemp)"
  trap 'rm -f "$CONFIG"' EXIT
  cat <<'EOF' > "$CONFIG"
steps:
  - name: us-docker.pkg.dev/cloud-builders/ga/v1/docker
    env: ['DOCKER_BUILDKIT=1']
    args: ['build', '-f', 'Dockerfile.dummy_ci', '-t', '$_IMAGE', '.']
images:
  - '$_IMAGE'
EOF

  gcloud builds submit \
    --project flutter-dashboard-dev \
    --region us-central1 \
    --ignore-file Dockerfile.dummy_ci.dockerignore \
    --config "$CONFIG" \
    --substitutions="_IMAGE=$IMAGE" \
    .

  gcloud run deploy dummy-ci \
    --image "$IMAGE" \
    --project flutter-dashboard-dev \
    --region us-central1 \
    --service-account dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com \
    --allow-unauthenticated
)
```

## Cloud KMS Provisioning & Key Rotation

`dummy_ci` signs outbound callback JWTs and publishes its ECDSA P-384 (`ES384`) JWKS from a Google Cloud KMS `EC_SIGN_P384_SHA384` asymmetric signing key so private key material never leaves Cloud KMS.

### 1. Create the Key Ring, CryptoKey, and Initial Version

```bash
gcloud kms keyrings create dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev

gcloud kms keys create dummy-ci \
  --keyring=dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev \
  --purpose=asymmetric-signing \
  --default-algorithm=ec-sign-p384-sha384 \
  --protection-level=software

# Inspect the initial public key:
gcloud kms keys versions get-public-key 1 \
  --key=dummy-ci \
  --keyring=dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev
```

### 2. Grant IAM Roles to the Cloud Run Service Account

```bash
gcloud kms keys add-iam-policy-binding dummy-ci \
  --keyring=dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com" \
  --role="roles/cloudkms.viewer"

gcloud kms keys add-iam-policy-binding dummy-ci \
  --keyring=dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com" \
  --role="roles/cloudkms.signerVerifier"
```

### 3. Zero-Downtime Key Rotation

Requires `roles/cloudkms.admin` on `flutter-dashboard-dev`.

1. Create a new enabled `EC_SIGN_P384_SHA384` key version (`dummy_ci` publishes all `ENABLED` `EC_SIGN_P384_SHA384` versions at `/api/v1/jwks` and signs callbacks with the oldest enabled `EC_SIGN_P384_SHA384` numeric version) and verify its algorithm:
   ```bash
   gcloud kms keys versions create \
     --key=dummy-ci --keyring=dummy-ci-jwks --location=global \
     --project=flutter-dashboard-dev
   gcloud kms keys versions list \
     --key=dummy-ci --keyring=dummy-ci-jwks --location=global \
     --project=flutter-dashboard-dev --format='table(name,algorithm,state)'
   ```
2. Wait at least 10 minutes (per RFC 610.0002 §9.3) so `/api/v1/jwks` and Cocoon cache the new public key before any callbacks are signed with it.
3. During a quiet window (or after in-flight callbacks signed with `<OLD_VERSION>` finish), disable the old version (`dummy_ci` invalidates its cached signing key on KMS sign failure and immediately cuts over to the next oldest enabled `EC_SIGN_P384_SHA384` version). Note that `/api/v1/jwks` publishes only `ENABLED` `EC_SIGN_P384_SHA384` KMS versions, so disabling `<OLD_VERSION>` drops it on cold instances and cache refreshes rather than keeping it published for the 10-minute post-retirement grace window in RFC 610.0002 §9.3:
   ```bash
   gcloud kms keys versions disable <OLD_VERSION> \
     --key=dummy-ci --keyring=dummy-ci-jwks --location=global \
     --project=flutter-dashboard-dev
   ```

#### One-Time Migration from `EC_SIGN_ED25519`

Migrating from `EdDSA` (`EC_SIGN_ED25519`) to `ES384` (`EC_SIGN_P384_SHA384`) is a coordinated breaking cutover (not zero-downtime); follow this order so the live Ed25519 revision stays healthy until cutover (`roles/cloudkms.admin` required):

1. **Before merging** (Cloud Run CD auto-deploys `^main$`), switch the CryptoKey default algorithm, create a P-384 version, and verify it appears as `EC_SIGN_P384_SHA384` / `ENABLED` (safe while the Ed25519 revision runs because it ignores non-Ed25519 versions):
   ```bash
   gcloud kms keys update dummy-ci --keyring=dummy-ci-jwks --location=global \
     --project=flutter-dashboard-dev --default-algorithm=ec-sign-p384-sha384
   gcloud kms keys versions create --key=dummy-ci --keyring=dummy-ci-jwks \
     --location=global --project=flutter-dashboard-dev
   gcloud kms keys versions list --key=dummy-ci --keyring=dummy-ci-jwks \
     --location=global --project=flutter-dashboard-dev \
     --format='table(name,algorithm,state)'
   ```
2. **Deploy the ES384 build** (coordinated with Cocoon switching to `ES384` — during an algorithm mismatch, `CocoonCallbackClient` treats HTTP `401`/`403` as a permanent failure and marks `callback_delivered: true` without retrying) and verify `/api/v1/jwks` publishes the `P-384` / `ES384` key.
3. **Disable `<OLD_VERSION>`** after verifying ES384 traffic (`gcloud kms keys versions disable <OLD_VERSION> ...`). Rolling back to the Ed25519 revision requires re-enabling it first via `gcloud kms keys versions enable <OLD_VERSION> ...`.

## Firestore & Cloud Tasks Provisioning

### 1. Create the Named Firestore Database (`dummy-ci`)

```bash
gcloud firestore databases create \
  --database=dummy-ci \
  --location=us-central1 \
  --type=firestore-native \
  --project=flutter-dashboard-dev
```

Grant `dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com` `roles/datastore.user` scoped to the `dummy-ci` Firestore database (via your project IAM policy / Gong config or `gcloud`):

```bash
gcloud projects add-iam-policy-binding flutter-dashboard-dev \
  --member="serviceAccount:dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com" \
  --role="roles/datastore.user" \
  --condition="expression=resource.name=='projects/flutter-dashboard-dev/databases/dummy-ci',title=dummy-ci-firestore-only"
```

### 2. Create the Cloud Tasks Delay Queue (`dummy-ci-delay-queue`)

```bash
gcloud tasks queues create dummy-ci-delay-queue \
  --location=us-central1 \
  --project=flutter-dashboard-dev
```

### 3. Grant Cloud Tasks & Self-ActAs IAM Bindings

Grant the Cloud Run service account permission to enqueue tasks on `dummy-ci-delay-queue` and mint OIDC tokens as itself for `/complete-run`:

```bash
gcloud tasks queues add-iam-policy-binding dummy-ci-delay-queue \
  --location=us-central1 \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com" \
  --role="roles/cloudtasks.enqueuer"

gcloud iam service-accounts add-iam-policy-binding \
  dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com" \
  --role="roles/iam.serviceAccountUser"
```

## Cloud Run Environment Variables

Configure the following environment variables on the `dummy-ci` Cloud Run service in `flutter-dashboard-dev` (`us-central1`):

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `SERVICE_BASE_URL` | Yes | — | Public HTTPS base URL of this Cloud Run service (e.g. `https://dummy-ci-<hash>-uc.a.run.app`) |
| `COCOON_JWKS_URL` | Yes | — | HTTPS URL of Cocoon's `GET /api/v1/jwks` (e.g. `https://flutter-dashboard-dev.appspot.com/api/v1/jwks`) |
| `COCOON_CALLBACK_URL` | Yes | — | HTTPS URL of Cocoon's `POST /api/v1/partner/callback` |
| `GCP_PROJECT_ID` | No | `flutter-dashboard-dev` | GCP project ID (falls back to `GOOGLE_CLOUD_PROJECT`) |
| `GCP_LOCATION` | No | `us-central1` | Cloud Run & Cloud Tasks region |
| `JWKS_KMS_KEY_NAME` | No | `projects/<project>/locations/global/keyRings/dummy-ci-jwks/cryptoKeys/dummy-ci` | Full Cloud KMS CryptoKey resource name |
| `FIRESTORE_DATABASE_ID` | No | `dummy-ci` | Named Firestore database ID (hyphens only) |
| `FIRESTORE_TASK_COLLECTION` | No | `task` | Firestore collection storing task documents |
| `CLOUD_TASKS_QUEUE` | No | `dummy-ci-delay-queue` | Cloud Tasks queue ID |
| `TASK_DELAY_SECONDS` | No | `300` | Delay before `/complete-run` executes |
| `COCOON_ISSUER` | No | `cocoon` | Expected `iss` claim on inbound Cocoon JWTs |
| `PARTNER_ISSUER` | No | `dummy-ci` | `iss` claim on outbound callback JWTs |
| `CLOUD_TASKS_SERVICE_ACCOUNT_EMAIL` | No | `dummy-ci@<project>.iam.gserviceaccount.com` | Service account email for Cloud Tasks OIDC tokens |
| `JWKS_CACHE_TTL_SECONDS` | No | `300` | In-memory cache TTL for JWKS |
| `JWKS_REFRESH_COOLDOWN_SECONDS` | No | `30` | Cooldown between forced Cocoon JWKS refreshes on unknown `kid` |
| `JWT_CLOCK_SKEW_SECONDS` | No | `60` | Allowed clock skew for JWT `exp`/`iat` checks |
| `JWT_OUTBOUND_TTL_SECONDS` | No | `300` | Lifetime of outbound signed callback JWTs |
| `ALLOW_INSECURE_LOCAL_URLS` | No | `false` | Set `true` only for local `http://` testing |

Apply environment variables to Cloud Run:

```bash
gcloud run services update dummy-ci \
  --project=flutter-dashboard-dev \
  --region=us-central1 \
  --set-env-vars="SERVICE_BASE_URL=https://dummy-ci-<SERVICE_HASH>-uc.a.run.app,COCOON_JWKS_URL=https://flutter-dashboard-dev.appspot.com/api/v1/jwks,COCOON_CALLBACK_URL=https://flutter-dashboard-dev.appspot.com/api/v1/partner/callback"
```

## Example Cocoon Dev `partner_config` Firestore Document

Register `dummy_ci` in Cocoon's `flutter-dashboard-dev` Firestore `partner_config` collection (Document ID equal to `task_name`, per RFC 610.0002 §§4.3.1, 9.1):

```json
{
  "slug": "flutter/flutter",
  "branches": ["master"],
  "task_name": "Dummy CI",
  "partner": "dummy-ci",
  "api_version": "v1",
  "enabled": true,
  "partner_webhook_url": "https://dummy-ci-<SERVICE_HASH>-uc.a.run.app/webhook",
  "partner_status_url": "https://dummy-ci-<SERVICE_HASH>-uc.a.run.app/status",
  "partner_keys_url": "https://dummy-ci-<SERVICE_HASH>-uc.a.run.app/api/v1/jwks"
}
```

## End-to-End Smoke Test

1. Verify health and published JWKS (confirm keys contain `"kty": "EC"`, `"crv": "P-384"`, and `"alg": "ES384"`):
   ```bash
   BASE_URL="https://dummy-ci-<SERVICE_HASH>-uc.a.run.app"
   curl -fsS "$BASE_URL/healthz"
   curl -fsS "$BASE_URL/api/v1/jwks" | jq .
   ```
2. Trigger a post-submit Pluggable CI run from Cocoon dev targeting `dummy-ci` (requires Cocoon dev to already be switched to `ES384`; otherwise send an ES384-signed `POST $BASE_URL/webhook` with `Content-Type: application/jwt`).
3. Confirm the task document appears in Firestore (`dummy-ci` database, `task` collection) with `status: "in_progress"` and `task_scheduled: true`, and that a delayed HTTP task is queued in `dummy-ci-delay-queue`.
4. Query `GET $BASE_URL/status?uid=<uid>` with a signed Cocoon Bearer JWT to verify `in_progress` status and log URLs, and visit `GET $BASE_URL/logs/<uid>/device_1_test_suite_1` to confirm synthetic log rendering.
5. Wait `TASK_DELAY_SECONDS` (default 300s) for Cloud Tasks to call `POST $BASE_URL/complete-run` with an OIDC token; confirm Firestore transitions to a terminal status with `callback_delivered: true` and Cocoon records the signed callback result.
