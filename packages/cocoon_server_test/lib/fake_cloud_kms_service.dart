// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:cocoon_server/cloud_kms_service.dart';
import 'package:cocoon_server/ec_p384_jwk.dart';
import 'package:meta/meta.dart';

/// In-memory fake implementation of [CloudKmsService] for tests and local dev.
final class FakeCloudKmsService implements CloudKmsService {
  /// Creates a [FakeCloudKmsService] optionally pre-populated with [versions].
  FakeCloudKmsService({
    Map<String, FakeKmsKeyVersion>? versions,
    this.signHandler,
  }) : _versions = <String, ({BigInt version, FakeKmsKeyVersion entry})>{} {
    if (versions != null) {
      for (final MapEntry(:key, :value) in versions.entries) {
        _versions[key] = (version: _parseVersionId(key), entry: value);
      }
    }
  }

  final Map<String, ({BigInt version, FakeKmsKeyVersion entry})> _versions;

  /// Optional custom signing callback for [asymmetricSign].
  ///
  /// Should return a 96-byte IEEE P1363 raw `R || S` ES384 signature. When
  /// `null`, [asymmetricSign] returns a 96-byte all-zero placeholder that does
  /// not verify as a valid ECDSA signature (and is rejected by
  /// [ecdsaP384RawSignatureToDer]).
  Future<Uint8List> Function(String keyVersionName, Uint8List data)?
  signHandler;

  /// Optional exception thrown by [listEnabledEcP384KeyVersionNames].
  Object? listError;

  /// Optional exception thrown by [getPublicKeyPem].
  Object? getPublicKeyError;

  /// Optional exception thrown by [asymmetricSign].
  Object? signError;

  /// Number of calls to [listEnabledEcP384KeyVersionNames].
  int listCallCount = 0;

  /// Number of calls to [getPublicKeyPem].
  int getPublicKeyCallCount = 0;

  /// Number of calls to [asymmetricSign].
  int signCallCount = 0;

  /// Whether [close] has been called on this fake.
  bool closed = false;

  static BigInt _parseVersionId(String versionName) {
    if (!CloudKmsService.isValidCryptoKeyVersionName(versionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$versionName".',
      );
    }
    return BigInt.parse(
      versionName.substring(versionName.lastIndexOf('/') + 1),
    );
  }

  /// Registers or updates a KMS key version [versionName] with [pem].
  void putKeyVersion(
    String versionName, {
    required String pem,
    String state = CloudKmsService.enabledState,
    String algorithm = CloudKmsService.ecP384Sha384Algorithm,
  }) {
    _versions[versionName] = (
      version: _parseVersionId(versionName),
      entry: FakeKmsKeyVersion(pem: pem, state: state, algorithm: algorithm),
    );
  }

  /// Removes a registered KMS key version [versionName].
  void removeKeyVersion(String versionName) {
    _versions.remove(versionName);
  }

  /// Removes all registered KMS key versions.
  void clear() => _versions.clear();

  void _ensureOpen() {
    if (closed) {
      throw StateError('FakeCloudKmsService has been closed.');
    }
  }

  @override
  Future<List<String>> listEnabledEcP384KeyVersionNames(
    String cryptoKeyName,
  ) async {
    _ensureOpen();
    listCallCount++;
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }
    if (listError != null) {
      throw listError!;
    }
    final prefix = '$cryptoKeyName/cryptoKeyVersions/';
    final matching = <({BigInt version, String name})>[
      for (final MapEntry(:key, :value) in _versions.entries)
        if (key.startsWith(prefix) &&
            value.entry.state == CloudKmsService.enabledState &&
            value.entry.algorithm == CloudKmsService.ecP384Sha384Algorithm)
          (version: value.version, name: key),
    ]..sort((a, b) => a.version.compareTo(b.version));
    return <String>[for (final item in matching) item.name];
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    _ensureOpen();
    getPublicKeyCallCount++;
    _parseVersionId(keyVersionName);
    if (getPublicKeyError != null) {
      throw getPublicKeyError!;
    }
    final version = _versions[keyVersionName]?.entry;
    if (version == null) {
      throw StateError('KMS key version not found: "$keyVersionName".');
    }
    if (version.state != CloudKmsService.enabledState &&
        version.state != 'DISABLED') {
      throw StateError(
        'KMS key version "$keyVersionName" public key is unavailable '
        '(state: "${version.state}").',
      );
    }
    if (version.algorithm != CloudKmsService.ecP384Sha384Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ecP384Sha384Algorithm} key for '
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
    _ensureOpen();
    signCallCount++;
    _parseVersionId(keyVersionName);
    if (data.isEmpty) {
      throw ArgumentError.value(
        data.length,
        'data',
        'Payload to sign must not be empty.',
      );
    }
    if (signError != null) {
      throw signError!;
    }
    final version = _versions[keyVersionName]?.entry;
    if (version == null) {
      throw StateError('KMS key version not found: "$keyVersionName".');
    }
    if (version.state != CloudKmsService.enabledState) {
      throw StateError(
        'KMS key version "$keyVersionName" is not enabled '
        '(state: "${version.state}").',
      );
    }
    if (version.algorithm != CloudKmsService.ecP384Sha384Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ecP384Sha384Algorithm} key for '
        '"$keyVersionName", got "${version.algorithm}".',
      );
    }
    final signature = signHandler != null
        ? await signHandler!(keyVersionName, data)
        : Uint8List(kEcP384SignatureLength);
    if (signature.length != kEcP384SignatureLength) {
      throw FormatException(
        'Expected $kEcP384SignatureLength-byte ES384 signature from Cloud KMS, '
        'got ${signature.length} bytes.',
      );
    }
    return signature;
  }

  @override
  void close() {
    closed = true;
  }
}

/// An in-memory representation of a Cloud KMS `CryptoKeyVersion` for
/// [FakeCloudKmsService].
@immutable
final class FakeKmsKeyVersion {
  /// Creates a [FakeKmsKeyVersion] with the given SPKI [pem], [state], and
  /// [algorithm].
  const FakeKmsKeyVersion({
    required this.pem,
    this.state = CloudKmsService.enabledState,
    this.algorithm = CloudKmsService.ecP384Sha384Algorithm,
  });

  /// SPKI PEM-encoded public key material.
  final String pem;

  /// Cloud KMS key version state (e.g., `ENABLED`, `DISABLED`).
  final String state;

  /// Cloud KMS key algorithm (e.g., `EC_SIGN_P384_SHA384`).
  final String algorithm;
}
