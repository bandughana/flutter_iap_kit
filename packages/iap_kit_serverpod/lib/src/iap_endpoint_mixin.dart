import 'dart:convert';

import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:serverpod/serverpod.dart';

/// Exception thrown by [IapEndpointMixin] methods on authentication, request
/// validation, or IAP domain errors.
class IapEndpointException implements Exception {
  /// Creates an endpoint exception matching [IapApiError] fields.
  const IapEndpointException(
    this.code,
    this.message, {
    this.statusCode = 400,
  });

  /// Stable machine-readable error code (see [IapErrorCodes]).
  final String code;

  /// Human-readable error summary.
  final String message;

  /// HTTP-equivalent status code (`401`, `400`, `409`, etc.).
  final int statusCode;

  /// Serializes this error in the same shape as [IapApiError.toJson].
  Map<String, Object?> toJson() => {
    'error': code,
    'message': message,
    'statusCode': statusCode,
  };

  @override
  String toString() => 'IapEndpointException($statusCode, $code): $message';
}

/// Mixin adding `iap_kit` RPC methods to a Serverpod [Endpoint].
///
/// Concrete endpoints mix this in and provide [iapService]:
/// ```dart
/// class BillingEndpoint extends Endpoint with IapEndpointMixin {
///   @override
///   IapService get iapService => myIapService;
/// }
/// ```
///
/// Request and response payloads use canonical JSON strings matching
/// `iap_kit_core` DTOs (`VerifyPurchaseRequest`, `VerifyPurchaseResponse`,
/// `EntitlementSnapshot`, etc.), so any Serverpod project can expose full IAP
/// endpoints without custom `.spy.yaml` protocol code generation.
mixin IapEndpointMixin on Endpoint {
  /// The shared [IapService] backing this endpoint.
  IapService get iapService;

  /// Resolves the authenticated app user identifier for [session].
  ///
  /// Defaults to `session.authenticated?.userIdentifier`. Return `null` or an
  /// empty string to reject the call with `401` /
  /// [IapErrorCodes.unauthenticated].
  Future<String?> resolveUserId(Session session) async =>
      session.authenticated?.userIdentifier;

  /// Verifies a store purchase JSON payload ([VerifyPurchaseRequest]) and
  /// returns a JSON-encoded [VerifyPurchaseResponse].
  Future<String> verify(Session session, String requestJson) => _guard(() async {
    final userId = await _requireUserId(session);
    final request = VerifyPurchaseRequest.fromJson(_decodeJsonMap(requestJson));
    final response = await iapService.verifyPurchase(userId, request);
    return jsonEncode(response.toJson());
  });

  /// Returns the caller's JSON-encoded [EntitlementSnapshot].
  Future<String> entitlements(Session session) => _guard(() async {
    final userId = await _requireUserId(session);
    final snapshot = await iapService.entitlements(userId);
    return jsonEncode(snapshot.toJson());
  });

  /// Returns the public Paystack product catalog as a JSON-encoded
  /// [PaystackProductsResponse].
  Future<String> paystackProducts(Session session) => _guard(() async {
    final catalog = await iapService.paystackProducts();
    return jsonEncode(catalog.toJson());
  });

  /// Creates a hosted Paystack checkout session from a JSON-encoded
  /// [PaystackCheckoutRequest] and returns a JSON-encoded
  /// [PaystackCheckoutResponse].
  Future<String> paystackCheckout(Session session, String requestJson) =>
      _guard(() async {
        final userId = await _requireUserId(session);
        final request = PaystackCheckoutRequest.fromJson(
          _decodeJsonMap(requestJson),
        );
        final response = await iapService.createPaystackCheckout(
          userId,
          request,
        );
        return jsonEncode(response.toJson());
      });

  /// Executes a Paystack subscription management action from a JSON-encoded
  /// [PaystackManageRequest] and returns a JSON-encoded
  /// [PaystackManageResponse].
  Future<String> paystackManage(Session session, String requestJson) =>
      _guard(() async {
        final userId = await _requireUserId(session);
        final request = PaystackManageRequest.fromJson(
          _decodeJsonMap(requestJson),
        );
        final response = await iapService.managePaystackSubscription(
          userId,
          request,
        );
        return jsonEncode(response.toJson());
      });

  Future<String> _requireUserId(Session session) async {
    final userId = await resolveUserId(session);
    if (userId == null || userId.isEmpty) {
      throw const IapEndpointException(
        IapErrorCodes.unauthenticated,
        'Authentication required.',
        statusCode: 401,
      );
    }
    return userId;
  }

  static Map<String, Object?> _decodeJsonMap(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('Expected a JSON object');
    }
    return decoded.cast<String, Object?>();
  }

  static Future<T> _guard<T>(Future<T> Function() fn) async {
    try {
      return await fn();
    } on IapEndpointException {
      rethrow;
    } on IapApiError catch (e) {
      throw IapEndpointException(e.code, e.message, statusCode: e.statusCode);
    } on InsufficientCreditsException catch (e) {
      throw IapEndpointException(
        'insufficient_credits',
        e.toString(),
        statusCode: 409,
      );
    } on FormatException catch (e) {
      throw IapEndpointException(
        IapErrorCodes.badRequest,
        e.message,
        statusCode: 400,
      );
    } on TypeError catch (e) {
      throw IapEndpointException(
        IapErrorCodes.badRequest,
        'Malformed request payload: $e',
        statusCode: 400,
      );
    }
  }
}
