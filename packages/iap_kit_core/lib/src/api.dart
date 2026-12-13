import 'package:meta/meta.dart';

import 'entitlement.dart';
import 'store.dart';

/// HTTP routes exposed by `iap_kit_server`'s framework-agnostic handler.
/// All paths are relative to a mount prefix chosen by the host app
/// (default `/iap`).
abstract final class IapApiPaths {
  /// POST, authenticated. Body: [VerifyPurchaseRequest].
  static const verify = '/verify';

  /// GET, authenticated. Returns [EntitlementSnapshot].
  static const entitlements = '/entitlements';

  /// GET, public. Returns [PaystackProductsResponse] (authoritative prices).
  static const paystackProducts = '/paystack/products';

  /// POST, authenticated. Body: [PaystackCheckoutRequest].
  static const paystackCheckout = '/paystack/checkout';

  /// POST, authenticated. Body: [PaystackManageRequest].
  static const paystackManage = '/paystack/manage';

  /// POST, public – App Store Server Notifications V2.
  static const appStoreWebhook = '/webhooks/app-store';

  /// POST, public (Pub/Sub push, OIDC-authenticated) – Play RTDN.
  static const googlePlayWebhook = '/webhooks/google-play';

  /// POST, public (HMAC-SHA512 signed) – Paystack events.
  static const paystackWebhook = '/webhooks/paystack';
}

/// Sent by the client after the store (or Paystack) reports a purchase.
///
/// The client never asserts *what* was bought or *whether* it is valid; it
/// only forwards the store artifact for the server to verify with the store.
@immutable
class VerifyPurchaseRequest {
  const VerifyPurchaseRequest({
    required this.store,
    required this.storeProductId,
    required this.verificationData,
    this.transactionId,
    this.isRestore = false,
  });

  final IapStore store;

  /// Product id as known by the store (used for routing/sanity only; the
  /// server trusts the store's answer, not this value).
  final String storeProductId;

  /// * App Store: StoreKit 2 JWS signed transaction
  ///   (`PurchaseDetails.verificationData.serverVerificationData`).
  /// * Google Play: the purchase token.
  /// * Paystack: the transaction reference.
  final String verificationData;

  /// App Store transaction id / Play order id / Paystack reference.
  final String? transactionId;

  /// Whether this came from a restore flow rather than a new purchase.
  final bool isRestore;

  Map<String, Object?> toJson() => {
    'store': store.wireName,
    'store_product_id': storeProductId,
    'verification_data': verificationData,
    if (transactionId != null) 'transaction_id': transactionId,
    'is_restore': isRestore,
  };

  factory VerifyPurchaseRequest.fromJson(Map<String, Object?> json) {
    final data = json['verification_data'];
    final product = json['store_product_id'];
    if (data is! String || data.isEmpty || product is! String) {
      throw const FormatException('verification_data/store_product_id missing');
    }
    return VerifyPurchaseRequest(
      store: IapStore.fromWire(json['store'] as String),
      storeProductId: product,
      verificationData: data,
      transactionId: json['transaction_id'] as String?,
      isRestore: (json['is_restore'] as bool?) ?? false,
    );
  }
}

enum VerificationOutcome {
  /// Valid and granted (or already granted – idempotent).
  verified('verified'),

  /// Valid but payment not completed yet (Ask to Buy, Play pending, cash).
  pending('pending'),

  /// The purchase is valid but already bound to a different user.
  ownedByAnotherUser('owned_by_another_user'),

  /// Definitively invalid (bad signature, wrong app, unknown product,
  /// refunded, expired, ...).
  rejected('rejected');

  const VerificationOutcome(this.wireName);
  final String wireName;

  static VerificationOutcome fromWire(String v) =>
      VerificationOutcome.values.firstWhere((o) => o.wireName == v);
}

@immutable
class VerifyPurchaseResponse {
  const VerifyPurchaseResponse({
    required this.outcome,
    required this.finishTransaction,
    required this.entitlements,
    this.productId,
    this.errorCode,
    this.message,
  });

  final VerificationOutcome outcome;

  /// Whether the client must now call `completePurchase` (finish the
  /// StoreKit transaction / let Play know it was handled).
  ///
  /// True once the server has durably processed the purchase (granted,
  /// rejected or owned elsewhere). False for pending or transient failures so
  /// the store redelivers the transaction later.
  final bool finishTransaction;
  final EntitlementSnapshot entitlements;

  /// Catalog product id, when known.
  final String? productId;
  final String? errorCode;
  final String? message;

  Map<String, Object?> toJson() => {
    'outcome': outcome.wireName,
    'finish_transaction': finishTransaction,
    'entitlements': entitlements.toJson(),
    if (productId != null) 'product_id': productId,
    if (errorCode != null) 'error_code': errorCode,
    if (message != null) 'message': message,
  };

  factory VerifyPurchaseResponse.fromJson(Map<String, Object?> json) =>
      VerifyPurchaseResponse(
        outcome: VerificationOutcome.fromWire(json['outcome'] as String),
        finishTransaction: json['finish_transaction'] as bool,
        entitlements: EntitlementSnapshot.fromJson(
          (json['entitlements'] as Map).cast<String, Object?>(),
        ),
        productId: json['product_id'] as String?,
        errorCode: json['error_code'] as String?,
        message: json['message'] as String?,
      );
}

/// Starts a Paystack checkout (one-time or plan subscription).
@immutable
class PaystackCheckoutRequest {
  const PaystackCheckoutRequest({
    required this.productId,
    required this.email,
    this.callbackUrl,
    this.quantity = 1,
  });

  /// Catalog product id.
  final String productId;

  /// Customer e-mail (required by Paystack).
  final String email;

  /// Where Paystack redirects after payment. Must be on the server's
  /// allow-list (open-redirect protection).
  final String? callbackUrl;

  /// Units for consumables (ignored for subscriptions/non-consumables).
  final int quantity;

  Map<String, Object?> toJson() => {
    'product_id': productId,
    'email': email,
    if (callbackUrl != null) 'callback_url': callbackUrl,
    'quantity': quantity,
  };

  factory PaystackCheckoutRequest.fromJson(Map<String, Object?> json) =>
      PaystackCheckoutRequest(
        productId: json['product_id'] as String,
        email: json['email'] as String,
        callbackUrl: json['callback_url'] as String?,
        quantity: (json['quantity'] as num?)?.toInt() ?? 1,
      );
}

@immutable
class PaystackCheckoutResponse {
  const PaystackCheckoutResponse({
    required this.authorizationUrl,
    required this.accessCode,
    required this.reference,
  });

  /// Hosted checkout URL to open (redirect / new tab / external browser).
  final String authorizationUrl;

  /// For Paystack InlineJS `resumeTransaction(accessCode)` on web.
  final String accessCode;

  /// Transaction reference – pass back to `/verify` afterwards.
  final String reference;

  Map<String, Object?> toJson() => {
    'authorization_url': authorizationUrl,
    'access_code': accessCode,
    'reference': reference,
  };

  factory PaystackCheckoutResponse.fromJson(Map<String, Object?> json) =>
      PaystackCheckoutResponse(
        authorizationUrl: json['authorization_url'] as String,
        accessCode: json['access_code'] as String,
        reference: json['reference'] as String,
      );
}

/// Price information for a Paystack-sold product, resolved server-side from
/// Paystack (plans) or the catalog (one-time).
@immutable
class PaystackProductInfo {
  const PaystackProductInfo({
    required this.productId,
    required this.amount,
    required this.currency,
    this.interval,
    this.name,
  });

  final String productId;

  /// Lowest currency unit.
  final int amount;
  final String currency;

  /// Paystack plan interval (`hourly`, `daily`, `weekly`, `monthly`,
  /// `quarterly`, `biannually`, `annually`), null for one-time.
  final String? interval;
  final String? name;

  Map<String, Object?> toJson() => {
    'product_id': productId,
    'amount': amount,
    'currency': currency,
    if (interval != null) 'interval': interval,
    if (name != null) 'name': name,
  };

  factory PaystackProductInfo.fromJson(Map<String, Object?> json) =>
      PaystackProductInfo(
        productId: json['product_id'] as String,
        amount: (json['amount'] as num).toInt(),
        currency: json['currency'] as String,
        interval: json['interval'] as String?,
        name: json['name'] as String?,
      );
}

@immutable
class PaystackProductsResponse {
  const PaystackProductsResponse(this.products);
  final List<PaystackProductInfo> products;

  Map<String, Object?> toJson() => {
    'products': [for (final p in products) p.toJson()],
  };

  factory PaystackProductsResponse.fromJson(Map<String, Object?> json) =>
      PaystackProductsResponse([
        for (final p in json['products'] as List)
          PaystackProductInfo.fromJson((p as Map).cast<String, Object?>()),
      ]);
}

/// Subscription management for Paystack (the platform stores have their own
/// native management UIs which must be used instead).
@immutable
class PaystackManageRequest {
  const PaystackManageRequest({required this.productId, this.cancel = false});

  final String productId;

  /// When true the subscription is disabled (stops renewing; access remains
  /// until the end of the paid period). Otherwise a manage link is returned.
  final bool cancel;

  Map<String, Object?> toJson() => {'product_id': productId, 'cancel': cancel};
  factory PaystackManageRequest.fromJson(Map<String, Object?> json) =>
      PaystackManageRequest(
        productId: json['product_id'] as String,
        cancel: (json['cancel'] as bool?) ?? false,
      );
}

@immutable
class PaystackManageResponse {
  const PaystackManageResponse({this.manageUrl, required this.entitlements});

  /// Paystack-hosted page to update card / cancel.
  final String? manageUrl;
  final EntitlementSnapshot entitlements;

  Map<String, Object?> toJson() => {
    if (manageUrl != null) 'manage_url': manageUrl,
    'entitlements': entitlements.toJson(),
  };

  factory PaystackManageResponse.fromJson(Map<String, Object?> json) =>
      PaystackManageResponse(
        manageUrl: json['manage_url'] as String?,
        entitlements: EntitlementSnapshot.fromJson(
          (json['entitlements'] as Map).cast<String, Object?>(),
        ),
      );
}

/// Error body returned with non-2xx responses.
@immutable
class IapApiError implements Exception {
  const IapApiError(this.code, this.message, {this.statusCode = 400});

  final String code;
  final String message;
  final int statusCode;

  Map<String, Object?> toJson() => {
    'error': {'code': code, 'message': message},
  };

  factory IapApiError.fromJson(Map<String, Object?> json, int statusCode) {
    final err = (json['error'] as Map?)?.cast<String, Object?>() ?? const {};
    return IapApiError(
      (err['code'] as String?) ?? 'unknown',
      (err['message'] as String?) ?? 'Unknown error',
      statusCode: statusCode,
    );
  }

  @override
  String toString() => 'IapApiError($statusCode, $code): $message';
}

/// Well-known error codes.
abstract final class IapErrorCodes {
  static const unauthenticated = 'unauthenticated';
  static const badRequest = 'bad_request';
  static const notFound = 'not_found';
  static const unknownProduct = 'unknown_product';
  static const storeNotConfigured = 'store_not_configured';
  static const invalidSignature = 'invalid_signature';
  static const invalidPurchase = 'invalid_purchase';
  static const wrongApp = 'wrong_app';
  static const wrongEnvironment = 'wrong_environment';
  static const accountMismatch = 'account_mismatch';
  static const ownedByAnotherUser = 'owned_by_another_user';
  static const refunded = 'refunded';
  static const expired = 'expired';
  static const storeUnavailable = 'store_unavailable';
  static const disallowedCallbackUrl = 'disallowed_callback_url';
  static const internal = 'internal';
}
