// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'google_auth_provider.dart';

/// Wraps Google Cloud Key Management Service (Cloud KMS) for Ed25519 asymmetric
/// signing keys used by Pluggable CI JWKS and outbound JWT signing.
abstract interface class CloudKmsService {
  /// Cloud KMS algorithm identifier for PureEdDSA on Curve25519.
  static const String ed25519Algorithm = 'EC_SIGN_ED25519';

  /// Expected raw signature length in bytes for Ed25519.
  static const int ed25519SignatureLength = 64;

  /// Cloud KMS CryptoKeyVersion state for active signing keys.
  static const String enabledState = 'ENABLED';

  /// Maximum payload size in bytes for Cloud KMS PureEdDSA (`EC_SIGN_ED25519`) signing.
  static const int maxPureEdDsaDataLength = 65536;

  static final RegExp _cryptoKeyNamePattern = RegExp(
    r'^projects/[A-Za-z0-9_-]+/locations/[A-Za-z0-9_-]+/keyRings/[A-Za-z0-9_-]+/cryptoKeys/[A-Za-z0-9_-]+$',
  );

  static final RegExp _cryptoKeyVersionNamePattern = RegExp(
    r'^projects/[A-Za-z0-9_-]+/locations/[A-Za-z0-9_-]+/keyRings/[A-Za-z0-9_-]+/cryptoKeys/[A-Za-z0-9_-]+/cryptoKeyVersions/[1-9][0-9]*$',
  );

  /// Returns whether [name] is a valid Cloud KMS CryptoKey resource name:
  /// `projects/{project}/locations/{location}/keyRings/{keyRing}/cryptoKeys/{cryptoKey}`.
  static bool isValidCryptoKeyName(String name) =>
      _cryptoKeyNamePattern.hasMatch(name);

  /// Returns whether [name] is a valid Cloud KMS CryptoKeyVersion resource name:
  /// `projects/{project}/locations/{location}/keyRings/{keyRing}/cryptoKeys/{cryptoKey}/cryptoKeyVersions/{version}`.
  static bool isValidCryptoKeyVersionName(String name) =>
      _cryptoKeyVersionNamePattern.hasMatch(name);

  /// Selects the oldest key version name from [versionNames] using numeric
  /// comparison on the trailing `/cryptoKeyVersions/{id}` segment.
  ///
  /// Accepts an unsorted list so callers do not have to rely on a
  /// [CloudKmsService] implementation's ordering (and validates every entry).
  /// Throws a [StateError] if [versionNames] is empty, or a [FormatException]
  /// if any entry is not a valid CryptoKeyVersion resource name.
  static String selectOldestKeyVersionName(List<String> versionNames) {
    if (versionNames.isEmpty) {
      throw StateError('No enabled Cloud KMS key versions available.');
    }
    String? oldestName;
    BigInt? oldestNumber;
    for (final name in versionNames) {
      if (!isValidCryptoKeyVersionName(name)) {
        throw FormatException(
          'Invalid Cloud KMS CryptoKeyVersion resource name: "$name".',
        );
      }
      final number = BigInt.parse(name.substring(name.lastIndexOf('/') + 1));
      if (oldestNumber == null || number < oldestNumber) {
        oldestNumber = number;
        oldestName = name;
      }
    }
    return oldestName!;
  }

  /// Creates a [CloudKmsService] authenticated via [authProvider].
  ///
  /// Takes ownership of the authenticated client returned by
  /// `authProvider.createClient` and closes it in [close] (leaving any
  /// caller-supplied [baseClient] open).
  static Future<CloudKmsService> from(
    GoogleAuthProvider authProvider, {
    http.Client? baseClient,
  }) async {
    final client = await authProvider.createClient(
      scopes: const <String>[kms.CloudKMSApi.cloudkmsScope],
      baseClient: baseClient,
    );
    return _GoogleCloudKmsService(kms.CloudKMSApi(client), ownedClient: client);
  }

  /// Creates a [CloudKmsService] backed by the provided [api].
  @visibleForTesting
  factory CloudKmsService.fromApi(kms.CloudKMSApi api) = _GoogleCloudKmsService;

  /// Lists all `ENABLED` `EC_SIGN_ED25519` [kms.CryptoKeyVersion] resource names
  /// under [cryptoKeyName], deduplicated and sorted ascending numerically by
  /// version ID.
  Future<List<String>> listEnabledEd25519KeyVersionNames(String cryptoKeyName);

  /// Fetches the SPKI PEM-encoded Ed25519 public key for [keyVersionName].
  Future<String> getPublicKeyPem(String keyVersionName);

  /// Signs raw [data] using PureEdDSA (`EC_SIGN_ED25519`) with [keyVersionName].
  ///
  /// Returns the raw 64-byte Ed25519 signature.
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data);

  /// Releases any underlying HTTP client owned by this service.
  ///
  /// May be called more than once. After the first call, every other method
  /// throws a [StateError].
  void close();
}

final class _GoogleCloudKmsService implements CloudKmsService {
  _GoogleCloudKmsService(this._api, {http.Client? ownedClient})
    : _ownedClient = ownedClient;

  static const int _maxListPages = 100;
  static final RegExp _versionIdPattern = RegExp(r'^[1-9][0-9]*$');

  final kms.CloudKMSApi _api;
  final http.Client? _ownedClient;
  bool _closed = false;

  void _ensureOpen() {
    if (_closed) {
      throw StateError('CloudKmsService has been closed.');
    }
  }

  static ({BigInt id, String name})? _parseEnabledEd25519Version(
    kms.CryptoKeyVersion version,
    String versionPrefix,
  ) {
    if (version.state != CloudKmsService.enabledState ||
        version.algorithm != CloudKmsService.ed25519Algorithm) {
      return null;
    }
    final name = version.name;
    if (name == null || !name.startsWith(versionPrefix)) {
      return null;
    }
    final suffix = name.substring(versionPrefix.length);
    if (!_versionIdPattern.hasMatch(suffix)) {
      return null;
    }
    return (id: BigInt.parse(suffix), name: name);
  }

  static String? _nextPageToken(
    String? nextPageToken, {
    required Set<String> seenPageTokens,
    required int pageCount,
    required String cryptoKeyName,
  }) {
    if (nextPageToken == null || nextPageToken.isEmpty) {
      return null;
    }
    if (!seenPageTokens.add(nextPageToken)) {
      throw FormatException(
        'Cloud KMS returned repeated pagination token "$nextPageToken" '
        'for "$cryptoKeyName".',
      );
    }
    if (pageCount >= _maxListPages) {
      throw FormatException(
        'Cloud KMS pagination exceeded $_maxListPages pages for '
        '"$cryptoKeyName".',
      );
    }
    return nextPageToken;
  }

  @override
  Future<List<String>> listEnabledEd25519KeyVersionNames(
    String cryptoKeyName,
  ) async {
    _ensureOpen();
    if (!CloudKmsService.isValidCryptoKeyName(cryptoKeyName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKey resource name: "$cryptoKeyName".',
      );
    }

    final versionPrefix = '$cryptoKeyName/cryptoKeyVersions/';
    final versionsById = <BigInt, String>{};
    final seenPageTokens = <String>{};
    var pageCount = 0;
    String? pageToken;
    while (true) {
      pageCount++;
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
        if (_parseEnabledEd25519Version(version, versionPrefix)
            case final parsed?) {
          versionsById[parsed.id] = parsed.name;
        }
      }
      pageToken = _nextPageToken(
        response.nextPageToken,
        seenPageTokens: seenPageTokens,
        pageCount: pageCount,
        cryptoKeyName: cryptoKeyName,
      );
      if (pageToken == null) {
        break;
      }
    }

    final sortedIds = [...versionsById.keys]..sort();
    return [for (final id in sortedIds) versionsById[id]!];
  }

  @override
  Future<String> getPublicKeyPem(String keyVersionName) async {
    _ensureOpen();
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
        'Cloud KMS returned public key for "${publicKey.name}", '
        'expected "$keyVersionName".',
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
    _ensureOpen();
    if (!CloudKmsService.isValidCryptoKeyVersionName(keyVersionName)) {
      throw FormatException(
        'Invalid Cloud KMS CryptoKeyVersion resource name: "$keyVersionName".',
      );
    }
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

    // PureEdDSA (EC_SIGN_ED25519) signs raw message bytes in `data` (not `digest`).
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
    if (response.name != keyVersionName) {
      throw FormatException(
        'Cloud KMS signed with "${response.name}", '
        'expected "$keyVersionName".',
      );
    }
    final encodedSignature = response.signature;
    if (encodedSignature == null || encodedSignature.isEmpty) {
      throw FormatException(
        'Cloud KMS returned an empty signature for "$keyVersionName".',
      );
    }
    final signature = base64Decode(encodedSignature);
    if (signature.length != CloudKmsService.ed25519SignatureLength) {
      throw FormatException(
        'Expected ${CloudKmsService.ed25519SignatureLength}-byte Ed25519 '
        'signature from Cloud KMS, got ${signature.length} bytes.',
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
