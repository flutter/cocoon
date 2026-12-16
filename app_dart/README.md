# Dart backend for cocoon

This folder contains a Dart based backend for Cocoon.

## Building and running

### Prerequisites

* Install the Google Cloud Developer Tools Command Line Interface
([`gcloud`](https://cloud.google.com/sdk/docs/quickstarts)). Then initialize it
and authenticate yourself by running:

```sh
gcloud auth application-default login
gcloud init
```
* [Install Flutter](https://flutter.dev/docs/get-started/install )
```sh
export PATH="$PATH":"path/to/flutter/bin/"
flutter upgrade
flutter pub get
export PATH="$PATH":"path/to/flutter/bin/cache/dart-sdk/bin/"
```

* Set the GOOGLE_CLOUD_PROJECT Environment Variable

```sh
export GOOGLE_CLOUD_PROJECT=flutter-dashboard
```

### Running the tests

```sh
$ dart test
```

### Running codegen

#### JSON

To update the JSON serialization generated code, run:

```sh
$ dart run build_runner build
```

Any updates should be checked into source control.

#### Mockito
To generate Mockito mock classes, run:

```sh
$ dart run build_runner build
```

#### Protobuf

To update the Protocol Buffer generated code:

1. Activate and run protofu

   ```shell
   dart pub global activate protofu
   protofu
   ```

2. Format

   ```shell
   dart format .
   ```

3. Remove the unused generated files:

   ```shell
   find . -regex '.*\.\(pbjson\|pbserver\)\.dart' -delete
   ```

   or

   ```shell
   find -E . -regex '.*(pbserver|pbjson)\.dart'  -delete
   ```

   (you can remove the `*.pbenum.dart` files too, except for protobuffers that actually define enums,
   like `scheduler.proto`)

### Local development

#### Using physical machine

* Starting server

```sh
dart run tool/local_server.dart
```

If you see `Serving requests at http://localhost:8080/` the dev server is working.

#### Using Docker

* Running a local development instance

Once you've installed Docker and have the `docker` command-line tool in
your path, then you can use the following commands to build, run, stop,
and kill a local development instance.

```sh
# Build the docker image (run from the repository root)
$ docker build -t local -f Dockerfile.app_dart .

# Start the local container, clearing the console buffer and tailing the logs
$ container_id="$(docker run -d -p 8080:8080 local)" && \
    clear && \
    printf '\e[3J' && \
    docker logs $container_id -f

# Stop the local Docker container
$ docker container ls|grep local|tr -s ' '|cut -d' ' -f1|xargs docker container stop

# Remove the local Docker image
$ docker images|grep local|tr -s ' '|cut -d' ' -f3|xargs docker rmi -f
```

* ssh into instance

```sh
$ docker exec -it <container name> /bin/bash
```

### Deploying a release to App Engine

#### [Auto-deploy](go/cocoon-cloud-build#auto-deploy)
Cocoon auto deployment has been set up via
[Google Cloud Build](https://console.cloud.google.com/cloud-build/triggers?project=flutter-dashboard)
daily on Workdays.

#### [Manual-deploy](go/cocoon-cloud-build#manual-deploy)

* Using the cloud build

This is easy to deploy if you simply want a new version based on
the latest commit. Open
[Cloud Build dashboard](https://console.cloud.google.com/cloud-build/triggers?project=flutter-dashboard)
and click run in the push-master trigger ([example](https://screenshot.googleplex.com/4DDy4XdVQxMKqCd))

* Using a cocoon checkout
Let `PROJECT_ID` be the Google Cloud Project ID and `VERSION` be the version you're deploying to App Engine. Visit
https://console.cloud.google.com/appengine/versions?project=flutter-dashboard
for the list of current versions.

```sh
$ dart dev/deploy.dart --version version-$(git rev-parse --short HEAD) --project flutter-dashboard
```

The deploy script will build the Flutter project and copy it over for deployment.
Then it will use the Google Cloud CLI to deploy the project to AppEngine.

For more options run:

```sh
$ dart dev/deploy.dart --help
```

### Managing Pluggable CI JWKS keys (Cloud KMS)

Cocoon publishes ECDSA P-384 (`ES384`) public keys at `GET /api/v1/jwks` from
all `ENABLED` `EC_SIGN_P384_SHA384` versions of the Cloud KMS CryptoKey
configured in `jwksKmsKeyName` inside `app_dart/config.yaml`. Private keys stay
in Google Cloud KMS and never leave GCP.

#### Prerequisites

Your account needs `roles/cloudkms.admin` on the target GCP project. Add
`roles/cloudkms.publicKeyViewer` if you also want to inspect public key PEMs
directly from Cloud KMS.

For `flutter-dashboard`, request temporary write access via `go/grants` using
`flutter-infra-gcp-writers@twosync.google.com`, then authenticate with
`gcloud auth login`.

#### Provisioning or rotating a key with the helper script

Run the script from the repository root. Without `--create`, it prints the
`gcloud kms` commands without making changes:

```sh
./app_dart/tool/generate_jwks_key.sh
```

Pass `--create` to create the KeyRing and `EC_SIGN_P384_SHA384` CryptoKey if
they do not exist (or update an existing `EC_SIGN_ED25519` CryptoKey's default
algorithm to `ec-sign-p384-sha384`; keys with any other purpose or algorithm are
rejected), and generate a new key version:

```sh
# Production (flutter-dashboard)
./app_dart/tool/generate_jwks_key.sh --create

# Development (flutter-dashboard-dev)
./app_dart/tool/generate_jwks_key.sh --create --project flutter-dashboard-dev
```

Run `./app_dart/tool/generate_jwks_key.sh --help` to see all options
(`--project`, `--location`, `--keyring`, and `--key`). When rotating an existing
key, follow the verification and retirement steps below after creating the new
version.

#### Adding keys manually with gcloud

Set `PROJECT` to `flutter-dashboard` (prod) or `flutter-dashboard-dev` (dev),
then create the KeyRing and CryptoKey once per project:

```sh
PROJECT=flutter-dashboard

gcloud kms keyrings create cocoon-jwks \
  --location=global --project="$PROJECT"

gcloud kms keys create pluggable-ci \
  --keyring=cocoon-jwks --location=global --project="$PROJECT" \
  --purpose=asymmetric-signing \
  --default-algorithm=ec-sign-p384-sha384 \
  --protection-level=software
```

This creates version `1` automatically.

#### Rotating keys manually with gcloud

1. Set `PROJECT` and add a new `EC_SIGN_P384_SHA384` key version (when migrating
   from `EC_SIGN_ED25519`, uncomment the `gcloud kms keys update` step and
   create the new version before deploying the ES384 build; `/api/v1/jwks`
   serves only `EC_SIGN_P384_SHA384` and does not co-publish the old Ed25519
   key):

   ```sh
   PROJECT=flutter-dashboard

   # Only when migrating an existing EC_SIGN_ED25519 CryptoKey:
   # gcloud kms keys update pluggable-ci --keyring=cocoon-jwks \
   #   --location=global --project="$PROJECT" \
   #   --default-algorithm=ec-sign-p384-sha384

   gcloud kms keys versions create \
     --key=pluggable-ci --keyring=cocoon-jwks --location=global \
     --project="$PROJECT"
   ```

2. List active versions and verify the published key set:

   ```sh
   gcloud kms keys versions list \
     --key=pluggable-ci --keyring=cocoon-jwks --location=global \
     --project="$PROJECT"
   ```

   For same-algorithm `EC_SIGN_P384_SHA384` rotation, both the old and new
   versions should be `ENABLED` and appear at
   `https://dashboard.flutter.dev/api/v1/jwks`. (During an `EC_SIGN_ED25519`
   migration, only the new `EC_SIGN_P384_SHA384` version appears once the ES384
   build is deployed.)

3. Wait at least 10 minutes so Cocoon and partners refresh their cached JWKS,
   then retire the old version:

   ```sh
   # Disable the old version (reversible)
   gcloud kms keys versions disable <OLD_VERSION_NUMBER> \
     --key=pluggable-ci --keyring=cocoon-jwks --location=global \
     --project="$PROJECT"

   # Or schedule permanent destruction (24-hour default grace period)
   gcloud kms keys versions destroy <OLD_VERSION_NUMBER> \
     --key=pluggable-ci --keyring=cocoon-jwks --location=global \
     --project="$PROJECT"
   ```

#### Granting App Engine access

After creating the CryptoKey for the first time, grant the App Engine service
account key-scoped permissions. These roles let Cocoon list active versions,
read public keys, and sign JWTs:

```sh
PROJECT=flutter-dashboard
gcloud kms keys add-iam-policy-binding pluggable-ci \
  --keyring=cocoon-jwks --location=global --project="$PROJECT" \
  --member="serviceAccount:${PROJECT}@appspot.gserviceaccount.com" \
  --role="roles/cloudkms.viewer"
gcloud kms keys add-iam-policy-binding pluggable-ci \
  --keyring=cocoon-jwks --location=global --project="$PROJECT" \
  --member="serviceAccount:${PROJECT}@appspot.gserviceaccount.com" \
  --role="roles/cloudkms.signerVerifier"
```
