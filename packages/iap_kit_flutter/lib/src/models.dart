import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:meta/meta.dart';

/// How a pricing phase recurs for a subscription offer.
enum IapRecurrenceMode {
  /// Recurs indefinitely until the user cancels.
  infiniteRecurring,

  /// Applies for a fixed [IapPricingPhase.billingCycleCount] cycles (for
  /// example an introductory discount or free trial) before moving to the next
  /// phase.
  finiteRecurring,

  /// Single non-repeating charge.
  nonRecurring,
}

/// Individual pricing phase within a subscription offer (such as a free trial,
/// introductory discounted period, or standard recurring rate).
@immutable
class IapPricingPhase {
  /// Creates a pricing phase descriptor.
  const IapPricingPhase({
    required this.formattedPrice,
    required this.rawPrice,
    required this.currencyCode,
    required this.billingPeriod,
    this.billingCycleCount = 0,
    this.recurrenceMode = IapRecurrenceMode.infiniteRecurring,
  });

  /// Store-formatted display price for one cycle in this phase (or `'Free'`).
  final String formattedPrice;

  /// Numeric price in major currency units (`0` for free trials).
  final double rawPrice;

  /// ISO 4217 currency code.
  final String currencyCode;

  /// ISO 8601 duration of a single cycle in this phase (e.g. `P7D`, `P1M`).
  final String billingPeriod;

  /// Number of cycles this phase lasts when [recurrenceMode] is
  /// [IapRecurrenceMode.finiteRecurring].
  final int billingCycleCount;

  /// Recurrence behavior of this phase.
  final IapRecurrenceMode recurrenceMode;

  /// Whether this phase costs nothing (`rawPrice <= 0`).
  bool get isFreeTrial => rawPrice <= 0;
}

/// Subscription offer or Google Play base plan surfaced for a product.
@immutable
class IapSubscriptionOffer {
  /// Creates a normalized offer entry.
  const IapSubscriptionOffer({
    required this.id,
    this.basePlanId,
    this.offerId,
    this.offerTags = const [],
    required this.price,
    required this.rawPrice,
    required this.currencyCode,
    this.billingPeriod,
    this.pricingPhases = const [],
  });

  /// Offer token (Google Play `offerIdToken`) or store offer identifier.
  final String id;

  /// Google Play base plan identifier, when applicable.
  final String? basePlanId;

  /// Google Play discounted offer identifier (`null` for standard base plans).
  final String? offerId;

  /// Google Play offer tags.
  final List<String> offerTags;

  /// Standard display price (prefers recurring phase over intro/trial rate).
  final String price;

  /// Standard numeric price in major currency units.
  final double rawPrice;

  /// ISO 4217 currency code.
  final String currencyCode;

  /// Standard ISO 8601 billing period (for example `P1M` or `P1Y`).
  final String? billingPeriod;

  /// Ordered pricing phases from introductory/free-trial to ongoing recurring.
  final List<IapPricingPhase> pricingPhases;

  int get _recurringIndex {
    if (pricingPhases.isEmpty) return -1;
    final idx = pricingPhases.lastIndexWhere(
      (p) => p.recurrenceMode == IapRecurrenceMode.infiniteRecurring,
    );
    return idx >= 0 ? idx : pricingPhases.length - 1;
  }

  /// Ongoing recurring phase for this offer, when [pricingPhases] is populated.
  IapPricingPhase? get recurringPhase {
    final idx = _recurringIndex;
    return idx >= 0 ? pricingPhases[idx] : null;
  }

  /// Introductory / free-trial phases preceding [recurringPhase].
  List<IapPricingPhase> get introductoryPhases {
    final idx = _recurringIndex;
    if (idx <= 0) return const [];
    return List.unmodifiable(pricingPhases.sublist(0, idx));
  }

  /// Formatted price of the ongoing recurring phase (falls back to [price]).
  String get recurringPrice => recurringPhase?.formattedPrice ?? price;

  /// Numeric price of the ongoing recurring phase (falls back to [rawPrice]).
  double get recurringRawPrice => recurringPhase?.rawPrice ?? rawPrice;

  /// ISO 4217 currency code of [recurringPhase] (falls back to [currencyCode]).
  String get recurringCurrencyCode =>
      recurringPhase?.currencyCode ?? currencyCode;

  /// ISO 8601 billing period of [recurringPhase] (falls back to
  /// [billingPeriod]).
  String? get recurringBillingPeriod =>
      recurringPhase?.billingPeriod ?? billingPeriod;
}

/// Product ready to display in a Flutter paywall, pairing catalog metadata with
/// store-resolved localized pricing.
@immutable
class IapProduct {
  /// Creates a storefront product item.
  const IapProduct({
    required this.definition,
    required this.store,
    required this.storeProductId,
    required this.title,
    required this.description,
    required this.price,
    this.rawPrice,
    this.currencyCode,
    this.interval,
    this.billingPeriod,
    this.pricingPhases = const [],
    this.offers = const [],
  });

  /// Shared catalog product definition.
  final ProductDefinition definition;

  /// Store from which pricing was loaded.
  final IapStore store;

  /// Product identifier in [store].
  final String storeProductId;

  /// Localized title (falls back to [ProductDefinition.title] or `id`).
  final String title;

  /// Localized description from the store.
  final String description;

  /// Formatted display price (from StoreKit/Play or server Paystack catalog).
  final String price;

  /// Numeric price in major currency units, when known.
  final double? rawPrice;

  /// ISO 4217 currency code, when known.
  final String? currencyCode;

  /// Billing interval reported by Paystack (e.g. `monthly`, `annually`).
  final String? interval;

  /// ISO 8601 subscription period (for example `P1M`, `P1Y`, `P7D`), when
  /// reported by the store or derived from [interval].
  final String? billingPeriod;

  /// Ordered pricing phases (including introductory/free trials and ongoing
  /// recurring rate) when available from the store.
  final List<IapPricingPhase> pricingPhases;

  /// Available Google Play base plans / discounted offers.
  final List<IapSubscriptionOffer> offers;

  /// Catalog product identifier.
  String get id => definition.id;

  /// Product category (`consumable`, `nonConsumable`, `subscription`).
  ProductType get type => definition.type;

  int get _recurringIndex {
    if (pricingPhases.isEmpty) return -1;
    final idx = pricingPhases.lastIndexWhere(
      (p) => p.recurrenceMode == IapRecurrenceMode.infiniteRecurring,
    );
    return idx >= 0 ? idx : pricingPhases.length - 1;
  }

  /// Ongoing recurring phase when [pricingPhases] is present.
  IapPricingPhase? get recurringPhase {
    final idx = _recurringIndex;
    return idx >= 0 ? pricingPhases[idx] : null;
  }

  /// Introductory / free-trial phases preceding [recurringPhase].
  List<IapPricingPhase> get introductoryPhases {
    final idx = _recurringIndex;
    if (idx <= 0) return const [];
    return List.unmodifiable(pricingPhases.sublist(0, idx));
  }
}

/// Google Play subscription upgrade/downgrade replacement mode.
enum IapReplacementMode {
  /// Let Play use its default replacement policy.
  unknownReplacementMode,

  /// Immediate replacement with remaining value prorated as time.
  withTimeProration,

  /// Immediate replacement charging the prorated price difference.
  chargeProratedPrice,

  /// Immediate replacement charging the new price on the next renewal cycle.
  withoutProration,

  /// Replacement takes effect only when the current subscription expires.
  deferred,

  /// Immediate replacement charging full price immediately plus leftover time.
  chargeFullPrice,
}

/// Parameters for upgrading or downgrading an existing subscription on Google Play.
@immutable
class IapSubscriptionChange {
  /// Creates a subscription change instruction targeting [oldProductId] (either
  /// a catalog product id or a Play store product id).
  const IapSubscriptionChange({
    required this.oldProductId,
    this.replacementMode = IapReplacementMode.withTimeProration,
  });

  /// Existing subscription product identifier to replace.
  final String oldProductId;

  /// Proration/replacement mode passed to Google Play Billing.
  final IapReplacementMode replacementMode;
}

/// Launch mode used when redirecting users to Paystack hosted checkout.
enum PaystackCheckoutMode {
  /// Redirects the current browser tab (`_self`). Result completes on return
  /// via [IapKit.handleLaunchUri]. Ideal for Flutter Web.
  sameTab,

  /// Opens checkout in a new tab (`_blank`) while polling in the original tab.
  newTab,

  /// Opens checkout in an external browser while polling and resuming on
  /// `AppLifecycleState.resumed`. Ideal for desktop / non-store mobile builds.
  externalBrowser,
}

/// Synchronous outcome returned by web/desktop [PaymentProvider] purchases.
@immutable
class IapPurchaseResult {
  /// Creates a purchase verification result.
  const IapPurchaseResult({
    required this.outcome,
    required this.entitlements,
    this.productId,
    this.errorCode,
    this.message,
  });

  /// Authoritative outcome from the backend `/verify` endpoint.
  final VerificationOutcome outcome;

  /// Latest authoritative user entitlements.
  final EntitlementSnapshot entitlements;

  /// Catalog product identifier, when resolved.
  final String? productId;

  /// Error code if rejected or owned by another user.
  final String? errorCode;

  /// Optional detail message from the server.
  final String? message;
}

/// Real-time lifecycle events emitted on `IapKit.events`.
sealed class IapPurchaseEvent {
  const IapPurchaseEvent({required this.store, this.productId});

  /// Payment store associated with this event.
  final IapStore store;

  /// Catalog or store product identifier, when available.
  final String? productId;
}

/// Transaction is awaiting completion or deferred approval (e.g. Ask to Buy,
/// cash/pending Play purchase, or queued awaiting user sign-in).
final class IapPurchasePending extends IapPurchaseEvent {
  /// Creates a pending purchase event.
  const IapPurchasePending({
    required super.store,
    super.productId,
    this.message,
  });

  /// Optional human-readable pending reason.
  final String? message;
}

/// Purchase verified authoritatively by the server and reflected in [entitlements].
final class IapPurchaseVerified extends IapPurchaseEvent {
  /// Creates a verified purchase event.
  const IapPurchaseVerified({
    required super.store,
    required this.entitlements,
    super.productId,
    this.isRestore = false,
  });

  /// Latest server-authoritative entitlement snapshot.
  final EntitlementSnapshot entitlements;

  /// Whether this came from a restore flow.
  final bool isRestore;
}

/// Store purchase is valid, but already linked to another app account.
final class IapPurchaseOwnedByAnotherUser extends IapPurchaseEvent {
  /// Creates an account conflict event.
  const IapPurchaseOwnedByAnotherUser({
    required super.store,
    required this.entitlements,
    super.productId,
    this.message,
  });

  /// Current account's untouched entitlements.
  final EntitlementSnapshot entitlements;

  /// Optional explanation from the server.
  final String? message;
}

/// Purchase was definitively rejected (invalid signature, wrong app, refunded,
/// expired, etc.).
final class IapPurchaseRejected extends IapPurchaseEvent {
  /// Creates a rejected purchase event.
  const IapPurchaseRejected({
    required super.store,
    required this.entitlements,
    super.productId,
    this.errorCode,
    this.message,
  });

  /// Server error code from [IapErrorCodes].
  final String? errorCode;

  /// Optional human-readable rejection reason.
  final String? message;

  /// Current account entitlements snapshot.
  final EntitlementSnapshot entitlements;
}

/// User dismissed or canceled the native checkout flow.
final class IapPurchaseCanceled extends IapPurchaseEvent {
  /// Creates a cancellation event.
  const IapPurchaseCanceled({required super.store, super.productId});
}

/// Store or backend error during checkout or verification.
final class IapPurchaseError extends IapPurchaseEvent {
  /// Creates an error event.
  const IapPurchaseError({
    required super.store,
    required this.error,
    super.productId,
  });

  /// Underlying exception or error details.
  final Object error;
}

/// Hosted checkout page (e.g. Paystack) was opened for the user.
final class IapCheckoutLaunched extends IapPurchaseEvent {
  /// Creates a checkout launched event.
  const IapCheckoutLaunched({
    required super.store,
    required super.productId,
    required this.reference,
    required this.authorizationUrl,
  });

  /// Payment reference to verify upon completion.
  final String reference;

  /// Hosted checkout URL opened in the browser.
  final String authorizationUrl;
}
