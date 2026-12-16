// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:googleapis/cloudkms/v1.dart' as kms;
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'ec_p384_jwk.dart';
import 'google_auth_provider.dart';

/// Wraps Google Cloud Key Management Service (Cloud KMS) for NIST P-384
/// (`EC_SIGN_P384_SHA384`) asymmetric signing keys used by Pluggable CI JWKS
/// publishing and outbound ES384 JWT signing.
abstract interface class CloudKmsService {
  /// Cloud KMS algorithm identifier for ECDSA on NIST P-384 with SHA-384.
  static const String ecP384Sha384Algorithm = 'EC_SIGN_P384_SHA384';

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

  /// Selects the oldest CryptoKeyVersion from [versionNames] by comparing the
  /// trailing numeric version ID (for example, `.../cryptoKeyVersions/2` is
  /// older than `.../cryptoKeyVersions/10`).
  ///
  /// Used for zero-downtime key rotation (RFC 610.0002 § 9.3): newly created
  /// versions are pre-published on `/api/v1/jwks` while outbound JWTs continue
  /// signing with the oldest enabled version until it is disabled.
  ///
  /// Throws a [StateError] if [versionNames] is empty, or a [FormatException]
  /// if any entry is not a valid CryptoKeyVersion name with a positive integer
  /// version ID.
  static String selectOldestKeyVersionName(List<String> versionNames) {
    if (versionNames.isEmpty) {
      throw StateError('No enabled Cloud KMS key versions available.');
    }

    String? bestName;
    BigInt? bestVersion;
    for (final name in versionNames) {
      if (!isValidCryptoKeyVersionName(name)) {
        throw FormatException(
          'Invalid Cloud KMS CryptoKeyVersion resource name: "$name".',
        );
      }
      final versionNumber = BigInt.parse(name.split('/').last);
      if (bestVersion == null || versionNumber < bestVersion) {
        bestVersion = versionNumber;
        bestName = name;
      }
    }
    return bestName!;
  }

  /// Creates a [CloudKmsService] authenticated via [authProvider].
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

  /// Creates a [CloudKmsService] authenticated via Application Default
  /// Credentials (ADC).
  static Future<CloudKmsService> fromApplicationDefaultCredentials({
    http.Client? baseClient,
  }) {
    return from(const GoogleAuthProvider(), baseClient: baseClient);
  }

  /// Creates a [CloudKmsService] backed by the provided [api].
  @visibleForTesting
  factory CloudKmsService.fromApi(kms.CloudKMSApi api) = _GoogleCloudKmsService;

  /// Lists all `ENABLED` `EC_SIGN_P384_SHA384` [kms.CryptoKeyVersion] resource
  /// names under [cryptoKeyName], deduplicated and sorted numerically by
  /// version ID.
  Future<List<String>> listEnabledEcP384KeyVersionNames(String cryptoKeyName);

  /// Fetches the SPKI PEM-encoded NIST P-384 public key for [keyVersionName].
  Future<String> getPublicKeyPem(String keyVersionName);

  /// Signs [data] by computing its SHA-384 digest and invoking Cloud KMS
  /// `asymmetricSign` with [keyVersionName] (`EC_SIGN_P384_SHA384`).
  ///
  /// Converts the ASN.1 DER ECDSA signature returned by Cloud KMS into the
  /// 96-byte IEEE P1363 raw `R || S` signature required by RFC 7518 Section
  /// 3.4 (`ES384`).
  Future<Uint8List> asymmetricSign(String keyVersionName, Uint8List data);

  /// Releases any underlying HTTP resources owned by this service.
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

  static ({BigInt id, String name})? _parseEnabledEcP384Version(
    kms.CryptoKeyVersion version,
    String versionPrefix,
  ) {
    if (version.state != CloudKmsService.enabledState ||
        version.algorithm != CloudKmsService.ecP384Sha384Algorithm) {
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
  Future<List<String>> listEnabledEcP384KeyVersionNames(
    String cryptoKeyName,
  ) async {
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
                'algorithm=${CloudKmsService.ecP384Sha384Algorithm}',
            pageToken: pageToken,
          );
      for (final version
          in response.cryptoKeyVersions ?? const <kms.CryptoKeyVersion>[]) {
        if (_parseEnabledEcP384Version(version, versionPrefix)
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

    final sortedIds = <BigInt>[...versionsById.keys]..sort();
    return <String>[for (final id in sortedIds) versionsById[id]!];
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
        'Cloud KMS returned public key for "${publicKey.name}", '
        'expected "$keyVersionName".',
      );
    }
    if (publicKey.algorithm != CloudKmsService.ecP384Sha384Algorithm) {
      throw FormatException(
        'Expected ${CloudKmsService.ecP384Sha384Algorithm} key for '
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
    if (data.isEmpty) {
      throw ArgumentError.value(
        data.length,
        'data',
        'Payload to sign must not be empty.',
      );
    }

    // EC_SIGN_P384_SHA384 signs a precomputed SHA-384 digest and returns an
    // ASN.1 DER Ecdsa-Sig-Value signature.
    final digestBytes = sha384.convert(data).bytes;
    final response = await _api
        .projects
        .locations
        .keyRings
        .cryptoKeys
        .cryptoKeyVersions
        .asymmetricSign(
          kms.AsymmetricSignRequest(
            digest: kms.Digest(sha384: base64Encode(digestBytes)),
          ),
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
    final derSignature = base64Decode(encodedSignature);
    return ecdsaP384DerSignatureToRaw(derSignature);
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
