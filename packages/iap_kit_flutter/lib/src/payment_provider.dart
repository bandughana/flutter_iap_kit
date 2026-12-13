import 'package:iap_kit_core/iap_kit_core.dart';

import 'models.dart';

/// Pluggable web/desktop payment provider contract (for example Paystack).
///
/// Implement this interface to add alternative non-store payment providers
/// (Stripe, Flutterwave, Paddle, etc.) for platforms without native StoreKit
/// or Google Play Billing.
abstract interface class PaymentProvider {
  /// Store identifier represented by this provider.
  IapStore get store;

  /// Stream of checkout and verification lifecycle events emitted by this
  /// provider.
  Stream<IapPurchaseEvent> get events;

  /// Loads storefront products with server-authoritative pricing.
  Future<List<IapProduct>> loadProducts(ProductCatalog catalog);

  /// Starts a purchase flow for [product] on behalf of [userId].
  ///
  /// Returns `null` when control leaves the current page (for example
  /// `PaystackCheckoutMode.sameTab`), where completion arrives later through
  /// [handleLaunchUri].
  Future<IapPurchaseResult?> buy({
    required ProductDefinition product,
    required String userId,
    String? email,
    int quantity = 1,
  });

  /// Handles deep links / web callback URLs carrying payment completion query
  /// parameters (such as `?reference=...` or `?trxref=...`).
  Future<IapPurchaseResult?> handleLaunchUri(Uri uri);

  /// Requests subscription cancellation or opens the provider's self-service
  /// subscription management portal.
  Future<EntitlementSnapshot> manageSubscription({
    required String productId,
    bool cancel = false,
  });

  /// Notifies the provider when the app returns to the foreground so background
  /// polling can re-check immediately.
  void onAppResumed();

  /// Releases any open timers, waiters, or resources.
  void dispose();
}
