# Dummy CI

`dummy_ci` is a standalone Dart web application implementing a Partner CI
service conforming to
[RFC 610.0002: Flutter Pluggable CI Design](https://github.com/flutter/rfc/blob/main/rfc/610.0002-flutter-pluggable-ci.md)
(tracking `flutter/flutter#197798`).

It is hosted on Google Cloud Run in GCP project `flutter-dashboard-dev`
(`us-central1`) and serves as:

1. End-to-end validation of Cocoon's Pluggable CI post-submit webhook, manual
   status reconciliation, and signed status callback workflows.
2. A self-contained Dart reference implementation of a Partner CI server.

## Local Development

Run the local development server with in-memory fakes (no GCP credentials
required):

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

### Native GitHub Continuous Deployment (Recommended)

Connect the `flutter/cocoon` repository (`main` branch) directly to Cloud Run
in the Google Cloud Console:

- **Project:** `flutter-dashboard-dev`
- **Service name:** `dummy-ci`
- **Region:** `us-central1`
- **Authentication:** Allow unauthenticated invocations (endpoints perform
  application-level JWT/OIDC verification)
- **Service account:** `flutter-dashboard-dev@appspot.gserviceaccount.com`
- **Source:** Continuously deploy from a repository (`flutter/cocoon`, branch
  `^main$`)
- **Build type:** `Dockerfile`
- **Build context directory:** `dummy_ci/`
- **Dockerfile path:** `dummy_ci/Dockerfile`
- **Included files filter:** `dummy_ci/**`

### Manual Source Deployment

```bash
gcloud run deploy dummy-ci \
  --source dummy_ci \
  --project flutter-dashboard-dev \
  --region us-central1 \
  --service-account flutter-dashboard-dev@appspot.gserviceaccount.com \
  --allow-unauthenticated
```

## Cloud KMS Provisioning & Key Rotation

`dummy_ci` signs outbound callback JWTs and publishes its Ed25519 JWKS from a
Google Cloud KMS `EC_SIGN_ED25519` asymmetric signing key so private key
material never leaves Cloud KMS.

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
  --default-algorithm=ec-sign-ed25519 \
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
  --member="serviceAccount:flutter-dashboard-dev@appspot.gserviceaccount.com" \
  --role="roles/cloudkms.viewer"

gcloud kms keys add-iam-policy-binding dummy-ci \
  --keyring=dummy-ci-jwks \
  --location=global \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:flutter-dashboard-dev@appspot.gserviceaccount.com" \
  --role="roles/cloudkms.signerVerifier"
```

### 3. Zero-Downtime Key Rotation

1. Create a new enabled Ed25519 key version (`dummy_ci` automatically signs
   with the highest numeric enabled version and publishes all enabled versions):
   ```bash
   gcloud kms keys versions create \
     --key=dummy-ci \
     --keyring=dummy-ci-jwks \
     --location=global \
     --project=flutter-dashboard-dev
   ```
2. Wait at least the JWKS cache TTL plus outbound JWT TTL (10+ minutes) so
   Cocoon caches the new key and in-flight callbacks finish.
3. Disable the old version:
   ```bash
   gcloud kms keys versions disable <OLD_VERSION> \
     --key=dummy-ci \
     --keyring=dummy-ci-jwks \
     --location=global \
     --project=flutter-dashboard-dev
   ```

## Firestore & Cloud Tasks Provisioning

### 1. Create the Named Firestore Database (`dummy-ci`)

```bash
gcloud firestore databases create \
  --database=dummy-ci \
  --location=us-central1 \
  --type=firestore-native \
  --project=flutter-dashboard-dev
```

Verify that `flutter-dashboard-dev@appspot.gserviceaccount.com` already has
Firestore access (for example, `roles/datastore.user` or `roles/editor` on
`flutter-dashboard-dev`):

```bash
gcloud projects get-iam-policy flutter-dashboard-dev \
  --flatten="bindings[].members" \
  --filter="bindings.members:serviceAccount:flutter-dashboard-dev@appspot.gserviceaccount.com" \
  --format="table(bindings.role)"
```

### 2. Create the Cloud Tasks Delay Queue (`dummy-ci-delay-queue`)

```bash
gcloud tasks queues create dummy-ci-delay-queue \
  --location=us-central1 \
  --project=flutter-dashboard-dev
```

### 3. Grant Cloud Tasks & Self-ActAs IAM Bindings

Grant the Cloud Run service account permission to enqueue tasks on
`dummy-ci-delay-queue` and mint OIDC tokens as itself for `/complete-run`:

```bash
gcloud tasks queues add-iam-policy-binding dummy-ci-delay-queue \
  --location=us-central1 \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:flutter-dashboard-dev@appspot.gserviceaccount.com" \
  --role="roles/cloudtasks.enqueuer"

gcloud iam service-accounts add-iam-policy-binding \
  flutter-dashboard-dev@appspot.gserviceaccount.com \
  --project=flutter-dashboard-dev \
  --member="serviceAccount:flutter-dashboard-dev@appspot.gserviceaccount.com" \
  --role="roles/iam.serviceAccountUser"
```
