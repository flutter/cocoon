// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import '../model/ed25519_jwk.dart';
import '../service/cloud_kms_service.dart';

/// In-memory fake implementation of [CloudKmsService] for tests and local dev.
final class FakeCloudKmsService implements CloudKmsService {
  /// Creates a [FakeCloudKmsService] optionally pre-populated with [versions].
  FakeCloudKmsService({
    Map<String, FakeKmsKeyVersion>? versions,
    this.signHandler,
  }) : _versions = <String, FakeKmsKeyVersion>{...?versions};

  final Map<String, FakeKmsKeyVersion> _versions;

  /// Optional custom signing callback for [asymmetricSign].
  Future<Uint8List> Function(String keyVersionName, Uint8List data)?
  signHandler;

  /// Optional exception thrown by [listEnabledEd25519KeyVersionNames].
  Object? listError;

  /// Optional exception thrown by [getPublicKeyPem].
  Object? getPublicKeyError;

  /// Optional exception thrown by [asymmetricSign].
  Object? signError;

  /// Number of calls to [listEnabledEd25519KeyVersionNames].
  int listCallCount = 0;

  /// Number of calls to [getPublicKeyPem].
  int getPublicKeyCallCount = 0;

  /// Number of calls to [asymmetricSign].
  int signCallCount = 0;

  /// Registers or updates a KMS key version [versionName] with [pem].
  void putKeyVersion(
    String versionName, {
    required String pem,
    String state = CloudKmsService.enabledState,
    String algorithm = CloudKmsService.ed25519Algorithm,
  }) {
    _versions[versionName] = FakeKmsKeyVersion(
      pem: pem,
      state: state,
      algorithm: algorithm,
    );
  }

  /// Removes a registered KMS key version [versionName].
  void removeKeyVersion(String versionName) {
    _versions.remove(versionName);
  }

  /// Removes all registered KMS key versions.
  void clear() => _versions.clear();

  @override
  Future<List<String>> listEnabledEd25519KeyVersionNames(
    String cryptoKeyName,
  ) async {
    listCallCount++;
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }
    if (listError != null) {
      Error.throwWithStackTrace(listError!, StackTrace.current);
    }
    final prefix = '$cryptoKeyName/cryptoKeyVersions/';
    return <String>[
      for (final entry in _versions.entries)
        if (entry.key.startsWith(prefix) &&
            CloudKmsService.isValidCryptoKeyVersionName(entry.key) &&
            entry.value.state == CloudKmsService.enabledState &&
            entry.value.algorithm == CloudKmsService.ed25519Algorithm)
          entry.key,
    ];
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    getPublicKeyCallCount++;
    if (!CloudKmsService.isValidCryptoKeyVersionName(keyVersionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$keyVersionName".',
      );
    }
    if (getPublicKeyError != null) {
      Error.throwWithStackTrace(getPublicKeyError!, StackTrace.current);
    }
    final version = _versions[keyVersionName];
    if (version == null) {
      throw StateError('KMS key version not found: "$keyVersionName".');
    }
    if (version.algorithm != CloudKmsService.ed25519Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ed25519Algorithm} key for '
        '"$keyVersionName", got "${version.algorithm}".',
      );
    }
    if (version.pem.trim().isEmpty) {
      throw FormatException(
        'Cloud KMS returned an empty public key PEM for "$keyVersionName".',
      );
    }
    return version.pem;
  }

  @override
  Future<Uint8List> asymmetricSign(
    String keyVersionName,
    Uint8List data,
  ) async {
    signCallCount++;
    if (!CloudKmsService.isValidCryptoKeyVersionName(keyVersionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$keyVersionName".',
      );
    }
    if (signError != null) {
      Error.throwWithStackTrace(signError!, StackTrace.current);
    }
    final version = _versions[keyVersionName];
    if (version == null) {
      throw StateError('KMS key version not found: "$keyVersionName".');
    }
    if (version.state != CloudKmsService.enabledState) {
      throw StateError(
        'KMS key version "$keyVersionName" is ${version.state}, '
        'expected ${CloudKmsService.enabledState}.',
      );
    }
    if (version.algorithm != CloudKmsService.ed25519Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ed25519Algorithm} key for '
        '"$keyVersionName", got "${version.algorithm}".',
      );
    }
    if (signHandler != null) {
      return signHandler!(keyVersionName, data);
    }
    return Uint8List(kEd25519SignatureLength);
  }

  @override
  void close() {}
}

/// Stored metadata for a single fake Cloud KMS key version.
final class FakeKmsKeyVersion {
  /// Creates a [FakeKmsKeyVersion].
  const FakeKmsKeyVersion({
    required this.pem,
    this.state = CloudKmsService.enabledState,
    this.algorithm = CloudKmsService.ed25519Algorithm,
  });

  /// SPKI PEM public key returned by [FakeCloudKmsService.getPublicKeyPem].
  final String pem;

  /// Cloud KMS key version state (defaults to `ENABLED`).
  final String state;

  /// Cloud KMS key algorithm (defaults to `EC_SIGN_ED25519`).
  final String algorithm;
}
