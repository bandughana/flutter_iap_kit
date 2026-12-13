import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/ecc/api.dart';

import '../core/ports.dart';
import 'signed_data_verifier.dart';
import 'x509_ec.dart';

/// App Store Connect In-App Purchase API key credentials (`.p8` EC key).
@immutable
class AppStoreServerApiKey {
  const AppStoreServerApiKey({
    required this.issuerId,
    required this.keyId,
    required this.privateKeyPem,
  });

  /// Issuer ID (UUID) from App Store Connect > Users and Access > Integrations > In-App Purchase.
  final String issuerId;

  /// Key ID (10-character alphanumeric string).
  final String keyId;

  /// Contents of the downloaded `SubscriptionKey_<keyId>.p8` PEM file.
  final String privateKeyPem;
}

/// Client for Apple's App Store Server API (v1).
///
/// Generates and caches short-lived ES256 JWT bearer tokens and handles
/// production-first with sandbox fallback when configured.
class AppStoreServerApiClient {
  AppStoreServerApiClient({
    required this.bundleId,
    required this.apiKey,
    this.environments = AppStoreEnvironmentPolicy.productionWithSandboxFallback,
    http.Client? httpClient,
    DateTime Function()? clock,
    this.requestTimeout = const Duration(seconds: 15),
    Uri? productionBaseUrl,
    Uri? sandboxBaseUrl,
  }) : _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null,
       _clock = clock ?? DateTime.now,
       _productionBaseUrl = productionBaseUrl ?? defaultProductionBaseUrl,
       _sandboxBaseUrl = sandboxBaseUrl ?? defaultSandboxBaseUrl,
       _privateKey = parseEcPrivateKeyPem(apiKey.privateKeyPem);

  static final defaultProductionBaseUrl = Uri.parse(
    'https://api.storekit.itunes.apple.com',
  );
  static final defaultSandboxBaseUrl = Uri.parse(
    'https://api.storekit-sandbox.itunes.apple.com',
  );

  /// Apple App Store Server API error codes indicating a transaction does not
  /// exist in the queried environment.
  static const int transactionIdNotFoundError = 4040010;
  static const int originalTransactionIdNotFoundError = 4040005;

  final String bundleId;
  final AppStoreServerApiKey apiKey;
  final AppStoreEnvironmentPolicy environments;
  final Duration requestTimeout;

  final http.Client _http;
  final bool _ownsHttp;
  final DateTime Function() _clock;
  final Uri _productionBaseUrl;
  final Uri _sandboxBaseUrl;
  final ECPrivateKey _privateKey;

  String? _cachedToken;
  DateTime? _cachedTokenExpiresAt;

  /// Generates (or returns a cached) ES256 App Store Connect JWT valid for
  /// 50 minutes (Apple allows up to 60 minutes).
  String bearerToken() {
    final now = _clock().toUtc();
    final expires = _cachedTokenExpiresAt;
    if (_cachedToken != null &&
        expires != null &&
        now.isBefore(expires.subtract(const Duration(minutes: 5)))) {
      return _cachedToken!;
    }
    final iat = now.millisecondsSinceEpoch ~/ 1000;
    final exp = iat + 3000; // 50 minutes
    final header = encodeBase64Url(
      utf8.encode(
        jsonEncode({'alg': 'ES256', 'kid': apiKey.keyId, 'typ': 'JWT'}),
      ),
    );
    final claims = encodeBase64Url(
      utf8.encode(
        jsonEncode({
          'iss': apiKey.issuerId,
          'iat': iat,
          'exp': exp,
          'aud': 'appstoreconnect-v1',
          'bid': bundleId,
        }),
      ),
    );
    final signingInput = '$header.$claims';
    final sig = signEs256(_asciiBytes(signingInput), _privateKey);
    final token = '$signingInput.${encodeBase64Url(sig)}';
    _cachedToken = token;
    _cachedTokenExpiresAt = DateTime.fromMillisecondsSinceEpoch(
      exp * 1000,
      isUtc: true,
    );
    return token;
  }

  /// Calls `GET /inApps/v1/transactions/{transactionId}`.
  Future<Map<String, Object?>> getTransactionInfo(
    String transactionId, {
    bool? forceSandbox,
  }) => _getJson(
    '/inApps/v1/transactions/${Uri.encodeComponent(transactionId)}',
    forceSandbox: forceSandbox,
  );

  /// Calls `GET /inApps/v1/subscriptions/{transactionId}`.
  Future<Map<String, Object?>> getAllSubscriptionStatuses(
    String transactionId, {
    bool? forceSandbox,
  }) => _getJson(
    '/inApps/v1/subscriptions/${Uri.encodeComponent(transactionId)}',
    forceSandbox: forceSandbox,
  );

  Future<Map<String, Object?>> _getJson(
    String path, {
    bool? forceSandbox,
  }) async {
    final bases = _candidateBaseUrls(forceSandbox);
    for (var i = 0; i < bases.length; i++) {
      final uri = bases[i].replace(path: path);
      final response = await _sendGet(uri);
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is! Map) {
          throw const StoreException(
            IapErrorCodes.storeUnavailable,
            'Unexpected non-object response from App Store Server API.',
            retryable: true,
          );
        }
        return decoded.cast<String, Object?>();
      }

      final errorBody = _tryDecodeMap(response.body);
      final appleErrorCode = (errorBody?['errorCode'] as num?)?.toInt();
      final appleMessage =
          (errorBody?['errorMessage'] as String?) ?? response.body;

      // Fallback from Production to Sandbox when Apple says tx is not found.
      final canFallback =
          i + 1 < bases.length &&
          response.statusCode == 404 &&
          (appleErrorCode == transactionIdNotFoundError ||
              appleErrorCode == originalTransactionIdNotFoundError ||
              appleErrorCode == null);
      if (canFallback) {
        continue;
      }

      if (response.statusCode == 401 ||
          response.statusCode == 429 ||
          response.statusCode >= 500) {
        throw StoreException(
          IapErrorCodes.storeUnavailable,
          'App Store Server API HTTP ${response.statusCode}: $appleMessage',
          retryable: true,
        );
      }

      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'App Store Server API rejected request (${response.statusCode}'
        '${appleErrorCode != null ? '/$appleErrorCode' : ''}): $appleMessage',
      );
    }

    throw const StoreException(
      IapErrorCodes.invalidPurchase,
      'Transaction not found in App Store.',
    );
  }

  List<Uri> _candidateBaseUrls(bool? forceSandbox) {
    if (forceSandbox != null) {
      final envName = forceSandbox ? 'Sandbox' : 'Production';
      if (!environments.allowsEnvironment(envName)) {
        throw StoreException(
          IapErrorCodes.wrongEnvironment,
          'Disallowed App Store environment "$envName".',
        );
      }
      return [forceSandbox ? _sandboxBaseUrl : _productionBaseUrl];
    }
    return switch (environments) {
      AppStoreEnvironmentPolicy.productionOnly => [_productionBaseUrl],
      AppStoreEnvironmentPolicy.sandboxOnly => [_sandboxBaseUrl],
      AppStoreEnvironmentPolicy.productionWithSandboxFallback => [
        _productionBaseUrl,
        _sandboxBaseUrl,
      ],
    };
  }

  Future<http.Response> _sendGet(Uri uri) async {
    try {
      return await _http
          .get(
            uri,
            headers: {
              'Authorization': 'Bearer ${bearerToken()}',
              'Accept': 'application/json',
            },
          )
          .timeout(requestTimeout);
    } on TimeoutException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'App Store Server API request timed out: $e',
        retryable: true,
      );
    } on SocketException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Network error calling App Store Server API: $e',
        retryable: true,
      );
    } on http.ClientException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'HTTP client error calling App Store Server API: $e',
        retryable: true,
      );
    }
  }

  static Map<String, Object?>? _tryDecodeMap(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } catch (_) {
      return null;
    }
  }

  void close() {
    if (_ownsHttp) _http.close();
  }
}

Uint8List _asciiBytes(String s) => Uint8List.fromList(ascii.encode(s));
