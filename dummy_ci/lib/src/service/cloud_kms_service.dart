// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:googleapis_auth/auth_io.dart' as auth;
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../model/ed25519_jwk.dart';

/// Wraps Google Cloud Key Management Service (Cloud KMS) for Ed25519 asymmetric
/// signing keys used by Partner CI JWKS publishing and outbound JWT signing.
abstract interface class CloudKmsService {
  /// Cloud KMS algorithm identifier for PureEdDSA on Curve25519.
  static const String ed25519Algorithm = 'EC_SIGN_ED25519';

  /// Cloud KMS CryptoKeyVersion state for active signing keys.
  static const String enabledState = 'ENABLED';

  static final RegExp _cryptoKeyNamePattern = RegExp(
    r'^projects/[A-Za-z0-9_-]+/locations/[A-Za-z0-9_-]+/'
    r'keyRings/[A-Za-z0-9_-]+/cryptoKeys/[A-Za-z0-9_-]+$',
  );

  static final RegExp _cryptoKeyVersionNamePattern = RegExp(
    r'^projects/[A-Za-z0-9_-]+/locations/[A-Za-z0-9_-]+/'
    r'keyRings/[A-Za-z0-9_-]+/cryptoKeys/[A-Za-z0-9_-]+/'
    r'cryptoKeyVersions/[1-9][0-9]*$',
  );

  /// Returns whether [name] is a valid Cloud KMS CryptoKey resource name:
  /// `projects/{project}/locations/{location}/keyRings/{keyRing}/cryptoKeys/{cryptoKey}`.
  static bool isValidCryptoKeyName(String name) =>
      _cryptoKeyNamePattern.hasMatch(name);

  /// Returns whether [name] is a valid Cloud KMS CryptoKeyVersion resource
  /// name:
  /// `projects/{project}/locations/{location}/keyRings/{keyRing}/cryptoKeys/{cryptoKey}/cryptoKeyVersions/{version}`.
  static bool isValidCryptoKeyVersionName(String name) =>
      _cryptoKeyVersionNamePattern.hasMatch(name);

  /// Selects the latest CryptoKeyVersion from [versionNames] by comparing the
  /// trailing numeric version ID (for example, `.../cryptoKeyVersions/10` is
  /// newer than `.../cryptoKeyVersions/2`).
  ///
  /// Throws a [StateError] if [versionNames] is empty, or a [FormatException]
  /// if any entry is not a valid CryptoKeyVersion name with a positive integer
  /// version ID.
  static String selectLatestKeyVersionName(List<String> versionNames) =>
      _selectKeyVersionName(versionNames, oldest: false);

  /// Selects the oldest CryptoKeyVersion from [versionNames] by comparing the
  /// trailing numeric version ID (for example, `.../cryptoKeyVersions/2` is
  /// older than `.../cryptoKeyVersions/10`).
  ///
  /// Used for zero-downtime key rotation (RFC 610.0002 § 9.3): newly created
  /// versions are pre-published on `/api/v1/jwks` while callbacks continue
  /// signing with the oldest enabled version until it is disabled.
  ///
  /// Throws a [StateError] if [versionNames] is empty, or a [FormatException]
  /// if any entry is not a valid CryptoKeyVersion name with a positive integer
  /// version ID.
  static String selectOldestKeyVersionName(List<String> versionNames) =>
      _selectKeyVersionName(versionNames, oldest: true);

  static String _selectKeyVersionName(
    List<String> versionNames, {
    required bool oldest,
  }) {
    if (versionNames.isEmpty) {
      throw StateError('No enabled Cloud KMS key versions available.');
    }

    String? bestName;
    int? bestVersion;
    for (final name in versionNames) {
      if (!isValidCryptoKeyVersionName(name)) {
        throw FormatException(
          'Invalid Cloud KMS CryptoKeyVersion resource name: "$name".',
        );
      }
      final versionSegment = name.split('/').last;
      final versionNumber = int.tryParse(versionSegment);
      if (versionNumber == null || versionNumber <= 0) {
        throw FormatException(
          'Invalid Cloud KMS CryptoKeyVersion ID in "$name" '
          '(expected positive integer).',
        );
      }
      final isBetter =
          bestVersion == null ||
          (oldest ? versionNumber < bestVersion : versionNumber > bestVersion);
      if (isBetter) {
        bestVersion = versionNumber;
        bestName = name;
      }
    }
    return bestName!;
  }

  /// Creates a [CloudKmsService] authenticated via Application Default
  /// Credentials (ADC).
  static Future<CloudKmsService> fromApplicationDefaultCredentials({
    http.Client? baseClient,
  }) async {
    final client = await auth.clientViaApplicationDefaultCredentials(
      scopes: const <String>[kms.CloudKMSApi.cloudkmsScope],
      baseClient: baseClient,
    );
    return _GoogleCloudKmsService(kms.CloudKMSApi(client), ownedClient: client);
  }

  /// Creates a [CloudKmsService] backed by the provided [api].
  @visibleForTesting
  factory CloudKmsService.fromApi(kms.CloudKMSApi api) = _GoogleCloudKmsService;

  /// Lists all `ENABLED` `EC_SIGN_ED25519` [kms.CryptoKeyVersion] resource
  /// names under [cryptoKeyName].
  Future<List<String>> listEnabledEd25519KeyVersionNames(String cryptoKeyName);

  /// Fetches the SPKI PEM-encoded Ed25519 public key for [keyVersionName].
  Future<String> getPublicKeyPem(String keyVersionName);

  /// Signs raw [data] using PureEdDSA (`EC_SIGN_ED25519`) with
  /// [keyVersionName].
  ///
  /// Returns the raw 64-byte Ed25519 signature.
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data);

  /// Releases any underlying HTTP resources owned by this service.
  void close();
}

final class _GoogleCloudKmsService implements CloudKmsService {
  _GoogleCloudKmsService(this._api, {http.Client? ownedClient})
    : _ownedClient = ownedClient;

  static const int _maxListPages = 20;

  final kms.CloudKMSApi _api;
  final http.Client? _ownedClient;
  bool _closed = false;

  @override
  Future<List<String>> listEnabledEd25519KeyVersionNames(
    String cryptoKeyName,
  ) async {
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }

    final versions = <String>[];
    final seenPageTokens = <String>{};
    String? pageToken;
    var pageCount = 0;
    do {
      if (++pageCount > _maxListPages) {
        throw const FormatException(
          'Cloud KMS key version pagination exceeded $_maxListPages pages.',
        );
      }
      final response = await _api
          .projects
          .locations
          .keyRings
          .cryptoKeys
          .cryptoKeyVersions
          .list(
            cryptoKeyName,
            filter:
                'state=${CloudKmsService.enabledState} AND '
                'algorithm=${CloudKmsService.ed25519Algorithm}',
            pageToken: pageToken,
          );
      for (final version
          in response.cryptoKeyVersions ?? const <kms.CryptoKeyVersion>[]) {
        final name = version.name;
        if (name != null &&
            version.state == CloudKmsService.enabledState &&
            version.algorithm == CloudKmsService.ed25519Algorithm) {
          versions.add(name);
        }
      }
      pageToken = response.nextPageToken;
      if (pageToken != null &&
          pageToken.isNotEmpty &&
          !seenPageTokens.add(pageToken)) {
        throw FormatException(
          'Cloud KMS pagination returned repeated nextPageToken: "$pageToken".',
        );
      }
    } while (pageToken != null && pageToken.isNotEmpty);

    return versions;
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    if (!CloudKmsService.isValidCryptoKeyVersionName(keyVersionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$keyVersionName".',
      );
    }

    final publicKey = await _api
        .projects
        .locations
        .keyRings
        .cryptoKeys
        .cryptoKeyVersions
        .getPublicKey(keyVersionName);
    if (publicKey.name != null && publicKey.name != keyVersionName) {
      throw FormatException(
        'Cloud KMS getPublicKey returned mismatched key version '
        '"${publicKey.name}", expected "$keyVersionName".',
      );
    }
    if (publicKey.algorithm != CloudKmsService.ed25519Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ed25519Algorithm} key for '
        '"$keyVersionName", got "${publicKey.algorithm}".',
      );
    }
    final pem = publicKey.pem;
    if (pem == null || pem.trim().isEmpty) {
      throw FormatException(
        'Cloud KMS returned an empty public key PEM for "$keyVersionName".',
      );
    }
    return pem;
  }

  @override
  Future<Uint8List> asymmetricSign(
    String keyVersionName,
    Uint8List data,
  ) async {
    if (!CloudKmsService.isValidCryptoKeyVersionName(keyVersionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$keyVersionName".',
      );
    }

    // PureEdDSA (EC_SIGN_ED25519) signs raw message bytes in `data` (not
    // `digest`).
    final response = await _api
        .projects
        .locations
        .keyRings
        .cryptoKeys
        .cryptoKeyVersions
        .asymmetricSign(
          kms.AsymmetricSignRequest(data: base64Encode(data)),
          keyVersionName,
        );
    if (response.name != null && response.name != keyVersionName) {
      throw FormatException(
        'Cloud KMS asymmetricSign returned mismatched key version '
        '"${response.name}", expected "$keyVersionName".',
      );
    }
    final encodedSignature = response.signature;
    if (encodedSignature == null || encodedSignature.isEmpty) {
      throw FormatException(
        'Cloud KMS returned an empty signature for "$keyVersionName".',
      );
    }
    final signature = base64Decode(encodedSignature);
    if (signature.length != kEd25519SignatureLength) {
      throw FormatException(
        'Expected $kEd25519SignatureLength-byte Ed25519 signature from '
        'Cloud KMS, got ${signature.length} bytes.',
      );
    }
    return signature;
  }

  @override
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _ownedClient?.close();
  }
}
