import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:meta/meta.dart';

import '../model/records.dart';
import '../repository/iap_repository.dart';

/// Raised by store modules. [retryable] distinguishes transient failures
/// (network, 5xx, rate limit → client must NOT finish the transaction; the
/// store will redeliver) from definitive rejections.
class StoreException implements Exception {
  const StoreException(this.code, this.message, {this.retryable = false});

  /// One of [IapErrorCodes].
  final String code;
  final String message;
  final bool retryable;

  @override
  String toString() => 'StoreException($code${retryable ? ', retryable' : ''}): $message';
}

/// Action to run after the purchase has been durably granted (Play
/// acknowledge / consume). Returns the record with `acknowledged` /
/// `consumed` updated. Failures are logged and retried on the next event;
/// the client's `completePurchase` also acknowledges as a fallback.
typedef PostGrantAction =
    Future<PurchaseRecord> Function(PurchaseRecord granted);

/// Framework-neutral view of an inbound HTTP request.
@immutable
class IapHttpRequest {
  IapHttpRequest({
    required this.method,
    required this.path,
    required Map<String, String> headers,
    required this.body,
    this.query = const {},
  }) : headers = {
         for (final e in headers.entries) e.key.toLowerCase(): e.value,
       };

  final String method;

  /// Path relative to the mount point, e.g. `/verify`.
  final String path;

  /// Lower-cased header names.
  final Map<String, String> headers;

  /// Raw body bytes (required verbatim for webhook signature checks).
  final Uint8List body;
  final Map<String, String> query;

  String get bodyText => utf8.decode(body);

  Object? get jsonBody => body.isEmpty ? null : jsonDecode(bodyText);

  String? header(String name) => headers[name.toLowerCase()];
}

/// Context supplied by the service to a verifier.
@immutable
class VerificationContext {
  const VerificationContext({
    required this.userId,
    required this.expectedAccountToken,
    required this.catalog,
    required this.repository,
    required this.now,
  });

  final String userId;

  /// `AccountToken.forUser(userId)` – compare with the store's
  /// appAccountToken / obfuscatedExternalAccountId.
  final String expectedAccountToken;
  final ProductCatalog catalog;
  final IapRepository repository;
  final DateTime now;
}

/// Context supplied by the service to a webhook notification handler.
@immutable
class NotificationContext {
  const NotificationContext({
    required this.catalog,
    required this.repository,
    required this.now,
  });

  final ProductCatalog catalog;
  final IapRepository repository;
  final DateTime now;
}

/// Result of verifying a purchase with the store.
@immutable
class StoreVerification {
  const StoreVerification(this.record, {this.afterGrant});

  /// Authoritative, normalized purchase state from the store. `userId` is
  /// only set when the store itself carries a trusted owner (Paystack
  /// metadata set by our server); platform stores leave it null.
  final PurchaseRecord record;
  final PostGrantAction? afterGrant;
}

/// A parsed, authenticated store notification.
@immutable
class StoreNotification {
  const StoreNotification({
    required this.eventId,
    required this.type,
    this.updates = const [],
    this.isTest = false,
  });

  /// Dedupe key (Apple `notificationUUID`, Pub/Sub `messageId`, Paystack
  /// event hash).
  final String eventId;

  /// Raw notification type (e.g. `DID_RENEW`, `SUBSCRIPTION_RENEWED`,
  /// `charge.success`), useful for hooks/logging.
  final String type;

  /// Authoritative state of affected purchases (re-fetched/verified).
  final List<StoreVerification> updates;
  final bool isTest;
}

/// Verifies client-submitted purchases with a store.
abstract interface class PurchaseVerifier {
  IapStore get store;

  /// Throws [StoreException] on failure.
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  );

  /// Re-fetches the authoritative state of a known record from the store
  /// (reconciliation, e.g. when a renewal notification was missed).
  Future<StoreVerification> refresh(PurchaseRecord record, ProductCatalog catalog);
}

/// Authenticates and parses store webhooks.
abstract interface class NotificationHandler {
  IapStore get store;

  /// Throws [StoreException] with [IapErrorCodes.invalidSignature] when the
  /// request is not authentic (→ HTTP 401), or a retryable one (→ HTTP 500
  /// so the sender retries).
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  );
}

/// App Store module (`AppStoreModule` in `src/apple`).
abstract interface class AppStoreGateway
    implements PurchaseVerifier, NotificationHandler {}

/// Google Play module (`GooglePlayModule` in `src/google`).
abstract interface class GooglePlayGateway
    implements PurchaseVerifier, NotificationHandler {}

/// Paystack module (`PaystackModule` in `src/paystack`).
abstract interface class PaystackGateway
    implements PurchaseVerifier, NotificationHandler {
  /// Initializes a Paystack transaction (with `plan` for subscriptions) and
  /// returns the hosted checkout details. [session] holds the server-chosen
  /// reference, product, quantity and expected price/plan; its reference
  /// and userId MUST be embedded in the transaction metadata.
  Future<PaystackCheckoutResponse> initializeCheckout(
    CheckoutSession session,
    ProductDefinition product, {
    String? callbackUrl,
  });

  /// Authoritative prices (plans fetched from Paystack).
  Future<List<PaystackProductInfo>> listProducts(ProductCatalog catalog);

  /// Paystack-hosted subscription management link.
  Future<String> manageLink(PurchaseRecord record);

  /// Disables auto-renewal; returns the updated record.
  Future<PurchaseRecord> cancel(PurchaseRecord record);
}

/// App hooks for side effects (analytics, emails, custom grants).
class IapHooks {
  const IapHooks({this.onPurchaseUpdated, this.onNotification});

  /// Called after a record was created/changed and persisted.
  final FutureOr<void> Function(PurchaseRecord current, PurchaseRecord? previous)?
  onPurchaseUpdated;

  /// Called for every authenticated, non-duplicate notification.
  final FutureOr<void> Function(IapStore store, StoreNotification notification)?
  onNotification;
}
