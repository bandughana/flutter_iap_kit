import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';

/// Client-side RPC transport bridging [IapKit] with your backend server.
///
/// Use [HttpIapBackend] for REST adapters (`iap_kit_relic`,
/// `iap_kit_firebase_functions`, Shelf, Dart Frog, Serverpod WebServer) or
/// implement this interface directly for custom RPC layers (such as Serverpod
/// endpoints).
abstract interface class IapBackend {
  /// Sends a purchase proof (App Store JWS, Play purchaseToken, or Paystack
  /// reference) to the server for authoritative verification.
  Future<VerifyPurchaseResponse> verifyPurchase(VerifyPurchaseRequest request);

  /// Fetches the currently signed-in user's authoritative entitlements and
  /// credit balances from the server.
  Future<EntitlementSnapshot> fetchEntitlements();

  /// Fetches server-authoritative Paystack product prices.
  Future<PaystackProductsResponse> fetchPaystackProducts();

  /// Starts a hosted Paystack checkout session on the server.
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  );

  /// Requests a Paystack subscription management link or cancels auto-renew.
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  );
}

/// Asynchronous provider returning the current user's auth token (for example a
/// Firebase ID token or JWT), or `null` when signed out.
typedef AuthTokenProvider = FutureOr<String?> Function();

/// HTTP/JSON implementation of [IapBackend] targeting endpoints mounted by
/// `IapHttpHandler`.
class HttpIapBackend implements IapBackend {
  /// Creates an HTTP backend pointing at [baseUri] (for example
  /// `Uri.parse('https://api.example.com/iap')`).
  HttpIapBackend({
    required this.baseUri,
    this.authTokenProvider,
    this.extraHeaders = const {},
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : _http = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  /// Base URL under which `iap_kit` routes are mounted (e.g. `/iap`).
  final Uri baseUri;

  /// Optional bearer token provider attached as `Authorization: Bearer <token>`.
  final AuthTokenProvider? authTokenProvider;

  /// Additional static headers sent with every request.
  final Map<String, String> extraHeaders;

  /// Per-request network timeout.
  final Duration timeout;

  final http.Client _http;
  final bool _ownsClient;

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(
    VerifyPurchaseRequest request,
  ) async {
    final json = await _postJson(IapApiPaths.verify, request.toJson());
    return VerifyPurchaseResponse.fromJson(json);
  }

  @override
  Future<EntitlementSnapshot> fetchEntitlements() async {
    final json = await _getJson(IapApiPaths.entitlements, authenticated: true);
    return EntitlementSnapshot.fromJson(json);
  }

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() async {
    final json = await _getJson(
      IapApiPaths.paystackProducts,
      authenticated: false,
    );
    return PaystackProductsResponse.fromJson(json);
  }

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) async {
    final json = await _postJson(
      IapApiPaths.paystackCheckout,
      request.toJson(),
    );
    return PaystackCheckoutResponse.fromJson(json);
  }

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) async {
    final json = await _postJson(
      IapApiPaths.paystackManage,
      request.toJson(),
    );
    return PaystackManageResponse.fromJson(json);
  }

  /// Releases the internal `http.Client` if one was created by this instance.
  void close() {
    if (_ownsClient) {
      _http.close();
    }
  }

  Future<Map<String, Object?>> _getJson(
    String path, {
    required bool authenticated,
  }) async {
    final headers = await _buildHeaders(
      includeAuth: authenticated,
      hasJsonBody: false,
    );
    final res = await _http.get(_resolve(path), headers: headers).timeout(timeout);
    return _decodeResponse(res);
  }

  Future<Map<String, Object?>> _postJson(
    String path,
    Map<String, Object?> body,
  ) async {
    final headers = await _buildHeaders(
      includeAuth: true,
      hasJsonBody: true,
    );
    final res = await _http
        .post(_resolve(path), headers: headers, body: jsonEncode(body))
        .timeout(timeout);
    return _decodeResponse(res);
  }

  Future<Map<String, String>> _buildHeaders({
    required bool includeAuth,
    required bool hasJsonBody,
  }) async {
    final headers = <String, String>{
      'Accept': 'application/json',
      ...extraHeaders,
    };
    if (hasJsonBody) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
    if (includeAuth && authTokenProvider != null) {
      final token = await authTokenProvider!();
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
    }
    return headers;
  }

  Uri _resolve(String routePath) {
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final cleanRoute = routePath.startsWith('/') ? routePath : '/$routePath';
    return baseUri.replace(path: '$basePath$cleanRoute');
  }

  static Map<String, Object?> _decodeResponse(http.Response response) {
    Map<String, Object?>? json;
    if (response.body.isNotEmpty) {
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          json = decoded.cast<String, Object?>();
        }
      } on FormatException {
        json = null;
      }
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      if (json == null) {
        throw IapApiError(
          IapErrorCodes.internal,
          'Expected JSON object response from IAP server.',
          statusCode: response.statusCode,
        );
      }
      return json;
    }

    if (json != null && json.containsKey('error')) {
      throw IapApiError.fromJson(json, response.statusCode);
    }

    final fallbackCode = response.statusCode == 401
        ? IapErrorCodes.unauthenticated
        : response.statusCode >= 500
        ? IapErrorCodes.internal
        : IapErrorCodes.badRequest;
    throw IapApiError(
      fallbackCode,
      response.body.isNotEmpty
          ? response.body
          : 'HTTP error ${response.statusCode}',
      statusCode: response.statusCode,
    );
  }
}
