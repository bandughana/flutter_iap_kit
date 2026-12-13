import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/asymmetric/api.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/signers/rsa_signer.dart';

import '../core/ports.dart';

/// Authenticates inbound Google Cloud Pub/Sub RTDN push requests.
abstract interface class PubSubPushAuth {
  /// Recommended production authenticator: verifies the `Authorization: Bearer`
  /// OIDC JWT issued by Google Pub/Sub against Google's JWK set.
  factory PubSubPushAuth.oidc({
    required String audience,
    String? serviceAccountEmail,
    http.Client? httpClient,
    Uri? jwksUri,
    Duration clockSkew = const Duration(minutes: 2),
    DateTime Function()? clock,
  }) => _OidcPubSubPushAuth(
    audience: audience,
    serviceAccountEmail: serviceAccountEmail,
    httpClient: httpClient,
    jwksUri: jwksUri ?? _OidcPubSubPushAuth.defaultJwksUri,
    clockSkew: clockSkew,
    clock: clock ?? DateTime.now,
  );

  /// Weaker alternative that checks a shared secret in the query string
  /// (`?token=...`) using constant-time comparison. Prefer [PubSubPushAuth.oidc]
  /// whenever possible.
  factory PubSubPushAuth.sharedSecretQueryToken(
    String token, {
    String queryParam = 'token',
  }) => _SharedSecretPubSubPushAuth(token, queryParam: queryParam);

  /// Development-only authenticator that accepts all push requests without
  /// verifying sender identity. Do NOT use in production.
  factory PubSubPushAuth.insecureAllowAll() => const _InsecurePubSubPushAuth();

  /// Throws [StoreException] with [IapErrorCodes.invalidSignature] if the
  /// request is not authentic, or a retryable [StoreException] if JWKS fetch
  /// fails transiently.
  Future<void> verify(IapHttpRequest request);
}

class _InsecurePubSubPushAuth implements PubSubPushAuth {
  const _InsecurePubSubPushAuth();

  @override
  Future<void> verify(IapHttpRequest request) async {}
}

class _SharedSecretPubSubPushAuth implements PubSubPushAuth {
  _SharedSecretPubSubPushAuth(this._expected, {required this.queryParam}) {
    if (_expected.isEmpty) {
      throw ArgumentError('Pub/Sub shared secret token must not be empty.');
    }
  }

  final String _expected;
  final String queryParam;

  @override
  Future<void> verify(IapHttpRequest request) async {
    final provided = request.query[queryParam];
    if (provided == null || !_constantTimeEquals(provided, _expected)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Invalid Pub/Sub push verification token.',
      );
    }
  }
}

class _OidcPubSubPushAuth implements PubSubPushAuth {
  _OidcPubSubPushAuth({
    required this.audience,
    required this.serviceAccountEmail,
    http.Client? httpClient,
    required this.jwksUri,
    required this.clockSkew,
    required this._clock,
  }) : _http = httpClient ?? http.Client();

  static final defaultJwksUri = Uri.parse(
    'https://www.googleapis.com/oauth2/v3/certs',
  );
  static const _sha256DigestOidHex = '0609608648016503040201';
  static const _allowedIssuers = {
    'accounts.google.com',
    'https://accounts.google.com',
  };

  final String audience;
  final String? serviceAccountEmail;
  final http.Client _http;
  final Uri jwksUri;
  final Duration clockSkew;
  final DateTime Function() _clock;

  Map<String, RSAPublicKey> _cachedKeys = const {};
  DateTime? _cacheExpiresAt;

  @override
  Future<void> verify(IapHttpRequest request) async {
    final authHeader = request.header('authorization');
    if (authHeader == null) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Missing Pub/Sub OIDC Authorization header.',
      );
    }
    final match = RegExp(
      r'^Bearer\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(authHeader.trim());
    if (match == null) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Authorization header must be Bearer <token>.',
      );
    }

    final jwt = match.group(1)!.trim();
    final parts = jwt.split('.');
    if (parts.length != 3 ||
        parts[0].isEmpty ||
        parts[1].isEmpty ||
        parts[2].isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Malformed Pub/Sub OIDC JWT.',
      );
    }

    final Map<String, Object?> header;
    final Map<String, Object?> claims;
    final Uint8List sigBytes;
    try {
      header = (jsonDecode(utf8.decode(_decodeBase64Url(parts[0]))) as Map)
          .cast<String, Object?>();
      claims = (jsonDecode(utf8.decode(_decodeBase64Url(parts[1]))) as Map)
          .cast<String, Object?>();
      sigBytes = _decodeBase64Url(parts[2]);
    } catch (e) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Invalid Pub/Sub OIDC JWT encoding: $e',
      );
    }

    if (header['alg'] != 'RS256') {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Unsupported Pub/Sub OIDC JWT alg "${header['alg']}".',
      );
    }

    final kid = header['kid'] as String?;
    final key = await _resolveKey(kid);
    if (key == null) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Unknown Google OIDC signing key "$kid".',
      );
    }

    final signingInput = Uint8List.fromList(
      ascii.encode('${parts[0]}.${parts[1]}'),
    );
    final signer = RSASigner(SHA256Digest(), _sha256DigestOidHex)
      ..init(false, PublicKeyParameter<RSAPublicKey>(key));
    if (!signer.verifySignature(signingInput, RSASignature(sigBytes))) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Pub/Sub OIDC JWT signature check failed.',
      );
    }

    final iss = claims['iss'] as String?;
    if (iss == null || !_allowedIssuers.contains(iss)) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Unexpected Pub/Sub OIDC issuer "$iss".',
      );
    }

    final aud = claims['aud'];
    final audValid =
        aud == audience || (aud is List && aud.contains(audience));
    if (!audValid) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Pub/Sub OIDC audience mismatch: expected "$audience", got "$aud".',
      );
    }

    final nowSec = _clock().toUtc().millisecondsSinceEpoch ~/ 1000;
    final skewSec = clockSkew.inSeconds;
    final exp = (claims['exp'] as num?)?.toInt();
    if (exp == null || nowSec > exp + skewSec) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Pub/Sub OIDC JWT has expired.',
      );
    }
    final iat = (claims['iat'] as num?)?.toInt();
    if (iat != null && iat > nowSec + skewSec) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Pub/Sub OIDC JWT issued in the future.',
      );
    }

    if (serviceAccountEmail != null) {
      final email = claims['email'] as String?;
      final verified = claims['email_verified'] == true;
      if (!verified || email != serviceAccountEmail) {
        throw StoreException(
          IapErrorCodes.invalidSignature,
          'Pub/Sub OIDC email mismatch: expected "$serviceAccountEmail", got "$email" (verified=$verified).',
        );
      }
    }
  }

  Future<RSAPublicKey?> _resolveKey(String? kid) async {
    if (kid == null || kid.isEmpty) return null;
    final now = _clock().toUtc();
    final expires = _cacheExpiresAt;
    if (expires != null && now.isBefore(expires)) {
      final hit = _cachedKeys[kid];
      if (hit != null) return hit;
    }

    final fresh = await _fetchJwks(now);
    return fresh[kid];
  }

  Future<Map<String, RSAPublicKey>> _fetchJwks(DateTime now) async {
    final http.Response res;
    try {
      res = await _http.get(jwksUri).timeout(const Duration(seconds: 10));
    } catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Failed fetching Google OIDC JWKS: $e',
        retryable: true,
      );
    }
    if (res.statusCode != 200) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google OIDC JWKS endpoint returned HTTP ${res.statusCode}.',
        retryable: true,
      );
    }
    final body = jsonDecode(res.body);
    if (body is! Map || body['keys'] is! List) {
      throw const StoreException(
        IapErrorCodes.storeUnavailable,
        'Malformed Google OIDC JWKS response.',
        retryable: true,
      );
    }

    final parsed = <String, RSAPublicKey>{};
    for (final raw in body['keys'] as List) {
      if (raw is! Map) continue;
      if (raw['kty'] != 'RSA') continue;
      final kid = raw['kid'] as String?;
      final nStr = raw['n'] as String?;
      final eStr = raw['e'] as String?;
      if (kid == null || nStr == null || eStr == null) continue;
      final n = _bytesToBigInt(_decodeBase64Url(nStr));
      final e = _bytesToBigInt(_decodeBase64Url(eStr));
      parsed[kid] = RSAPublicKey(n, e);
    }

    final maxAge = _parseCacheControlMaxAge(res.headers['cache-control']);
    _cachedKeys = parsed;
    _cacheExpiresAt = now.add(maxAge);
    return parsed;
  }

  static Duration _parseCacheControlMaxAge(String? header) {
    if (header == null) return const Duration(minutes: 5);
    final match = RegExp(r'max-age=(\d+)').firstMatch(header);
    if (match == null) return const Duration(minutes: 5);
    final secs = int.tryParse(match.group(1)!) ?? 300;
    return Duration(seconds: secs.clamp(30, 86400));
  }
}

bool _constantTimeEquals(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  if (ab.length != bb.length) return false;
  var diff = 0;
  for (var i = 0; i < ab.length; i++) {
    diff |= ab[i] ^ bb[i];
  }
  return diff == 0;
}

Uint8List _decodeBase64Url(String input) =>
    Uint8List.fromList(base64Url.decode(base64Url.normalize(input)));

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b & 0xff);
  }
  return result;
}
