# Flutter DEPS Autoroller

This package rolls external dependencies pinned in the `flutter/flutter` `DEPS`
file, manages roll pull requests on GitHub, and coordinates presubmit reruns and
merges with [`app_dart`][] and [`auto_submit`][]. Operators monitor and control
rolls from the Cocoon [`dashboard`][] at `/#/deps-autoroll`.

For architecture and design details, see [DESIGN.md](DESIGN.md).

[`app_dart`]: ../../app_dart/
[`auto_submit`]: ../../auto_submit/
[`dashboard`]: ../../dashboard/

## Developing

All commands below assume that you are in the `packages/deps_autoroll`
directory:

```sh
dart pub get
dart analyze
dart test
```

## Running the daemon

In production, the autoroller runs as a Cloud Run service built from
[`Dockerfile.deps_autoroll`](../../Dockerfile.deps_autoroll).

To run the daemon from source or inspect its command-line options:

```sh
dart run bin/deps_autoroll_daemon.dart --help
```
