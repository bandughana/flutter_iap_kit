import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:iap_kit_core/iap_kit_core.dart';

import '../core/ports.dart';
import 'apple_root_ca.dart';
import 'x509_ec.dart';

/// Environment policy controlling which App Store environments are accepted.
enum AppStoreEnvironmentPolicy {
  /// Production transactions and notifications only.
  productionOnly,

  /// Sandbox / TestFlight / Xcode StoreKit testing (when signed by Apple) only.
  sandboxOnly,

  /// Accept both Production and Sandbox (tries Production Server API first,
  /// falls back to Sandbox on 4040010/4040005). Useful during App Review and
  /// for TestFlight + Production unified backends.
  productionWithSandboxFallback,
}

extension AppStoreEnvironmentPolicyX on AppStoreEnvironmentPolicy {
  bool allowsEnvironment(String environment) => switch (this) {
    AppStoreEnvironmentPolicy.productionOnly => environment == 'Production',
    AppStoreEnvironmentPolicy.sandboxOnly => environment == 'Sandbox',
    AppStoreEnvironmentPolicy.productionWithSandboxFallback =>
      environment == 'Production' || environment == 'Sandbox',
  };
}

/// Pure-Dart implementation of Apple's App Store `SignedDataVerifier`.
///
/// Verifies StoreKit 2 `JWSTransaction`, `JWSRenewalInfo`, and App Store Server
/// Notifications V2 `signedPayload` JWS tokens offline against pinned Apple
/// Root CA certificates.
///
/// Note: Online OCSP certificate revocation checks are not performed; root
/// pinning, chain signature verification, Apple WWDR / receipt-signing OID
/// checks, and ES256 signature verification are enforced strictly offline.
class AppStoreSignedDataVerifier {
  AppStoreSignedDataVerifier({
    required this.bundleId,
    this.appAppleId,
    this.environments = AppStoreEnvironmentPolicy.productionWithSandboxFallback,
    List<Uint8List>? trustedRootCertificatesDer,
    this.verifyValidityDates = true,
    DateTime Function()? clock,
  }) : trustedRootCertificatesDer = List.unmodifiable(
         trustedRootCertificatesDer ?? [appleRootCaG3Der],
       ),
       _clock = clock ?? DateTime.now {
    if (this.trustedRootCertificatesDer.isEmpty) {
      throw ArgumentError('trustedRootCertificatesDer must not be empty');
    }
  }

  final String bundleId;
  final int? appAppleId;
  final AppStoreEnvironmentPolicy environments;
  final List<Uint8List> trustedRootCertificatesDer;
  final bool verifyValidityDates;
  final DateTime Function() _clock;

  static const _listEq = ListEquality<int>();

  /// Verifies the cryptographic signature and Apple x5c certificate chain of
  /// [jws], returning the decoded JSON payload map.
  ///
  /// Throws [StoreException] with [IapErrorCodes.invalidSignature] if verification
  /// fails.
  Map<String, Object?> verifyAndDecodePayload(String jws) {
    final parts = jws.split('.');
    if (parts.length != 3 ||
        parts[0].isEmpty ||
        parts[1].isEmpty ||
        parts[2].isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Malformed JWS compact serialization.',
      );
    }

    final Map<String, Object?> header;
    final Map<String, Object?> payload;
    final Uint8List rawSignature;
    try {
      final headerObj = jsonDecode(utf8.decode(decodeBase64Url(parts[0])));
      final payloadObj = jsonDecode(utf8.decode(decodeBase64Url(parts[1])));
      if (headerObj is! Map || payloadObj is! Map) {
        throw const FormatException('JWS header/payload must be JSON objects');
      }
      header = headerObj.cast<String, Object?>();
      payload = payloadObj.cast<String, Object?>();
      rawSignature = decodeBase64Url(parts[2]);
    } on FormatException catch (e) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Invalid JWS encoding: ${e.message}',
      );
    }

    if (header.containsKey('crit')) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Unsupported critical header "crit" in App Store JWS.',
      );
    }

    final alg = header['alg'];
    if (alg != 'ES256') {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Unexpected JWS algorithm "$alg"; expected ES256.',
      );
    }

    final x5cRaw = header['x5c'];
    if (x5cRaw is! List || x5cRaw.length != 3) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'App Store JWS header must contain a 3-certificate x5c chain.',
      );
    }

    final List<ParsedX509Certificate> certs;
    try {
      certs = [
        for (final entry in x5cRaw)
          if (entry is! String)
            throw const FormatException('x5c entry is not a string')
          else
            ParsedX509Certificate.fromDer(
              Uint8List.fromList(base64Decode(entry)),
            ),
      ];
    } catch (e) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Invalid x5c certificate chain: $e',
      );
    }

    final leaf = certs[0];
    final intermediate = certs[1];
    final root = certs[2];

    final rootTrusted = trustedRootCertificatesDer.any(
      (trusted) => _listEq.equals(root.derBytes, trusted),
    );
    if (!rootTrusted) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'App Store JWS root certificate is not in trustedRootCertificatesDer.',
      );
    }

    if (!intermediate.isCa) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Intermediate certificate must have basicConstraints CA=true.',
      );
    }
    if (!intermediate.hasExtension(AppleX509Oids.appleWwdrIntermediate)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Intermediate certificate missing Apple WWDR extension OID.',
      );
    }
    if (!leaf.hasExtension(AppleX509Oids.appleAppStoreReceiptLeaf)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Leaf certificate missing Apple receipt/App Store signing OID.',
      );
    }

    if (!verifyCertificateSignature(intermediate, root)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Intermediate certificate signature failed verification against root.',
      );
    }
    if (!verifyCertificateSignature(leaf, intermediate)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Leaf certificate signature failed verification against intermediate.',
      );
    }

    if (verifyValidityDates) {
      final signedMs = (payload['signedDate'] as num?)?.toInt();
      final effectiveDate = signedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(signedMs, isUtc: true)
          : _clock().toUtc();
      for (final cert in certs) {
        if (!cert.isValidAt(effectiveDate)) {
          throw StoreException(
            IapErrorCodes.invalidSignature,
            'Certificate in x5c chain is not valid at $effectiveDate.',
          );
        }
      }
    }

    final signingInput = Uint8List.fromList(
      ascii.encode('${parts[0]}.${parts[1]}'),
    );
    if (!verifyEs256JwsSignature(signingInput, rawSignature, leaf.ecPublicKey)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'App Store JWS ES256 signature verification failed.',
      );
    }

    return payload;
  }

  /// Verifies and validates an App Store transaction JWS (`JWSTransactionDecodedPayload`).
  Map<String, Object?> verifyTransaction(String jws) {
    final payload = verifyAndDecodePayload(jws);
    _checkBundleAndEnvironment(
      bundleId: payload['bundleId'] as String?,
      environment: payload['environment'] as String?,
      requireBundleId: true,
    );
    return payload;
  }

  /// Verifies and validates an App Store renewal info JWS (`JWSRenewalInfoDecodedPayload`).
  Map<String, Object?> verifyRenewalInfo(String jws) {
    final payload = verifyAndDecodePayload(jws);
    _checkBundleAndEnvironment(
      bundleId: null,
      environment: payload['environment'] as String?,
      requireBundleId: false,
    );
    return payload;
  }

  /// Verifies and validates an App Store Server Notification V2 outer `signedPayload`.
  Map<String, Object?> verifyNotification(String jws) {
    final payload = verifyAndDecodePayload(jws);
    final data =
        (payload['data'] as Map?)?.cast<String, Object?>() ??
        (payload['summary'] as Map?)?.cast<String, Object?>();
    if (data != null) {
      final env = data['environment'] as String?;
      final appId = (data['appAppleId'] as num?)?.toInt();
      _checkBundleAndEnvironment(
        bundleId: data['bundleId'] as String?,
        environment: env,
        appAppleId: appId,
        requireBundleId: true,
      );
    }
    return payload;
  }

  void _checkBundleAndEnvironment({
    required String? bundleId,
    required String? environment,
    int? appAppleId,
    required bool requireBundleId,
  }) {
    if (requireBundleId && bundleId != this.bundleId) {
      throw StoreException(
        IapErrorCodes.wrongApp,
        'Bundle id mismatch: expected "${this.bundleId}", got "$bundleId".',
      );
    }
    if (environment == null || !environments.allowsEnvironment(environment)) {
      throw StoreException(
        IapErrorCodes.wrongEnvironment,
        'Disallowed App Store environment "$environment".',
      );
    }
    if (this.appAppleId != null &&
        environment == 'Production' &&
        appAppleId != null &&
        appAppleId != this.appAppleId) {
      throw StoreException(
        IapErrorCodes.wrongApp,
        'appAppleId mismatch: expected ${this.appAppleId}, got $appAppleId.',
      );
    }
  }
}
