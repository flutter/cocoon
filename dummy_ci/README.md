# Dummy CI

`dummy_ci` is a standalone Dart web application implementing a Partner CI service conforming to [RFC 610.0002: Flutter Pluggable CI Design](https://github.com/flutter/rfc/blob/main/rfc/610.0002-flutter-pluggable-ci.md) (tracking `flutter/flutter#197798`).

It is hosted on Google Cloud Run in GCP project `flutter-dashboard-dev` (`us-central1`) and serves as:

1. End-to-end validation of Cocoon's Pluggable CI post-submit webhook, manual status reconciliation, and signed status callback workflows.
2. A self-contained Dart reference implementation of a Partner CI server.

## Local Development

```bash
cd dummy_ci
dart pub get
PORT=8080 dart run bin/server.dart
```

Verify the server is running:

```bash
curl -i http://localhost:8080/
curl -i http://localhost:8080/healthz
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
- **Build type:** Google Cloud's buildpacks (auto-detects Dart via `pubspec.yaml` and compiles `bin/server.dart`)
- **Build context directory:** `dummy_ci/`
- **Included files filter:** `dummy_ci/**`

### Manual Source Deployment

Deploy directly from source using Google Cloud's Dart buildpacks (built in GCP, no `Dockerfile` needed):

```bash
gcloud run deploy dummy-ci \
  --source dummy_ci \
  --project flutter-dashboard-dev \
  --region us-central1 \
  --service-account dummy-ci@flutter-dashboard-dev.iam.gserviceaccount.com \
  --allow-unauthenticated
```
