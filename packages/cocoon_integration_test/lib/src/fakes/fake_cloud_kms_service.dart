// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:cocoon_service/cocoon_service.dart';
import 'package:meta/meta.dart';

/// In-memory fake implementation of [CloudKmsService] for tests and local dev.
final class FakeCloudKmsService implements CloudKmsService {
  FakeCloudKmsService({
    Map<String, FakeKmsKeyVersion>? versions,
    this.signHandler,
  }) : _versions = <String, FakeKmsKeyVersion>{} {
    if (versions != null) {
      for (final MapEntry(:key, :value) in versions.entries) {
        _validateVersionName(key);
        _versions[key] = value;
      }
    }
  }

  final Map<String, FakeKmsKeyVersion> _versions;

  /// Optional custom signing callback for [asymmetricSign].
  Future<Uint8List> Function(String keyVersionName, Uint8List data)?
  signHandler;

  /// Optional exception thrown by [listEnabledEd25519KeyVersionNames].
  Object? listError;

  /// Optional exception thrown by [getPublicKeyPem].
  Object? getPublicKeyError;

  static void _validateVersionName(String versionName) {
    if (!CloudKmsService.isValidCryptoKeyVersionName(versionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$versionName".',
      );
    }
  }

  /// Registers or updates a KMS key version [versionName] with [pem].
  void putKeyVersion(
    String versionName, {
    required String pem,
    String state = CloudKmsService.enabledState,
    String algorithm = CloudKmsService.ed25519Algorithm,
  }) {
    _validateVersionName(versionName);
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
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }
    if (listError != null) {
      throw listError!;
    }
    final prefix = '$cryptoKeyName/cryptoKeyVersions/';
    return <String>[
      for (final entry in _versions.entries)
        if (entry.key.startsWith(prefix) &&
            CloudKmsService.isValidCryptoKeyVersionName(entry.key) &&
            entry.value.state == CloudKmsService.enabledState &&
            entry.value.algorithm == CloudKmsService.ed25519Algorithm)
          entry.key,
    ]..sort(CloudKmsService.compareCryptoKeyVersionNames);
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    _validateVersionName(keyVersionName);
    if (getPublicKeyError != null) {
      throw getPublicKeyError!;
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
    _validateVersionName(keyVersionName);
    if (data.isEmpty || data.length > CloudKmsService.maxPureEdDsaDataLength) {
      throw RangeError.range(
        data.length,
        1,
        CloudKmsService.maxPureEdDsaDataLength,
        'data',
        'PureEdDSA payload length must be between 1 and '
            '${CloudKmsService.maxPureEdDsaDataLength} bytes',
      );
    }
    final version = _versions[keyVersionName];
    if (version == null) {
      throw StateError('KMS key version not found: "$keyVersionName".');
    }
    if (version.state != CloudKmsService.enabledState) {
      throw StateError(
        'KMS key version "$keyVersionName" is not enabled '
        '(state: "${version.state}").',
      );
    }
    if (version.algorithm != CloudKmsService.ed25519Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ed25519Algorithm} key for '
        '"$keyVersionName", got "${version.algorithm}".',
      );
    }
    final signature = signHandler != null
        ? await signHandler!(keyVersionName, data)
        : Uint8List(kEd25519SignatureLength);
    if (signature.length != kEd25519SignatureLength) {
      throw FormatException(
        'Expected $kEd25519SignatureLength-byte Ed25519 signature from Cloud KMS, '
        'got ${signature.length} bytes.',
      );
    }
    return signature;
  }
}

/// An in-memory representation of a Cloud KMS `CryptoKeyVersion` for [FakeCloudKmsService].
@immutable
final class FakeKmsKeyVersion {
  /// Creates a [FakeKmsKeyVersion] with the given SPKI [pem], [state], and [algorithm].
  const FakeKmsKeyVersion({
    required this.pem,
    this.state = CloudKmsService.enabledState,
    this.algorithm = CloudKmsService.ed25519Algorithm,
  });

  /// SPKI PEM-encoded public key material.
  final String pem;

  /// Cloud KMS key version state (e.g., `ENABLED`, `DISABLED`).
  final String state;

  /// Cloud KMS key algorithm (e.g., `EC_SIGN_ED25519`).
  final String algorithm;
}
