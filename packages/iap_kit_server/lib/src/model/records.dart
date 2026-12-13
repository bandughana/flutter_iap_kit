import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:meta/meta.dart';

/// Server-side, normalized record of one store purchase / subscription
/// chain. Persisted by an [IapRepository].
///
/// Identity ([key]) per store:
/// * App Store subscription / non-consumable: `app_store:<originalTransactionId>`
/// * App Store consumable: `app_store:<transactionId>`
/// * Google Play: `google_play:<purchaseToken>`
/// * Paystack: `paystack:<initial transaction reference>` with aliases such as
///   `paystack:sub:<subscription_code>`.
@immutable
class PurchaseRecord {
  const PurchaseRecord({
    required this.key,
    required this.store,
    required this.productId,
    required this.storeProductId,
    required this.type,
    required this.state,
    required this.purchasedAt,
    required this.updatedAt,
    this.userId,
    this.aliases = const {},
    this.transactionId,
    this.originalTransactionId,
    this.orderId,
    this.expiresAt,
    this.gracePeriodExpiresAt,
    this.revokedAt,
    this.revocationReason,
    this.autoRenewing = false,
    this.isTrial = false,
    this.isSandbox = false,
    this.quantity = 1,
    this.acknowledged = false,
    this.consumed = false,
    this.creditsGranted = false,
    this.accountToken,
    this.linkedKey,
    this.supersededBy,
    this.storeData = const {},
  });

  static String keyFor(IapStore store, String id) => '${store.wireName}:$id';

  final String key;

  /// Additional unique lookup keys (e.g. Paystack subscription code).
  final Set<String> aliases;

  /// Owner. Null when first seen through a webhook before the client
  /// verified it (bound on first authenticated verify).
  final String? userId;

  final IapStore store;

  /// Catalog product id.
  final String productId;
  final String storeProductId;
  final ProductType type;
  final PurchaseState state;

  final String? transactionId;
  final String? originalTransactionId;
  final String? orderId;

  final DateTime purchasedAt;
  final DateTime? expiresAt;
  final DateTime? gracePeriodExpiresAt;
  final DateTime? revokedAt;
  final String? revocationReason;
  final bool autoRenewing;
  final bool isTrial;
  final bool isSandbox;
  final int quantity;

  /// Google Play acknowledgement done (purchases not acknowledged within
  /// 3 days are automatically refunded by Google).
  final bool acknowledged;

  /// Google Play consumable consumed (so it can be bought again).
  final bool consumed;

  /// Ledger credits already granted for this consumable.
  final bool creditsGranted;

  /// `appAccountToken` / `obfuscatedExternalAccountId` reported by the store.
  final String? accountToken;

  /// Key of the record this one replaces (Play `linkedPurchaseToken`:
  /// upgrades, downgrades, resubscribe).
  final String? linkedKey;

  /// Set when a newer record replaced this one; it no longer grants access.
  final String? supersededBy;

  /// Small amount of store-specific data (no secrets / PII).
  final Map<String, Object?> storeData;

  final DateTime updatedAt;

  Set<String> get allKeys => {key, ...aliases};

  /// Effective state at [now], defensively expiring stale records even if a
  /// notification was missed.
  PurchaseState effectiveState(DateTime now, {Duration leeway = Duration.zero}) {
    if (supersededBy != null) return PurchaseState.expired;
    if (revokedAt != null) return PurchaseState.revoked;
    if (type != ProductType.subscription) return state;
    if (state == PurchaseState.inGracePeriod) {
      final g = gracePeriodExpiresAt;
      if (g != null && now.isAfter(g.add(leeway))) return PurchaseState.onHold;
      return state;
    }
    if (state == PurchaseState.active) {
      final e = expiresAt;
      if (e != null && now.isAfter(e.add(leeway))) return PurchaseState.expired;
    }
    return state;
  }

  PurchaseRecord copyWith({
    String? key,
    Set<String>? aliases,
    String? userId,
    bool clearUserId = false,
    String? productId,
    String? storeProductId,
    ProductType? type,
    PurchaseState? state,
    String? transactionId,
    String? originalTransactionId,
    String? orderId,
    DateTime? purchasedAt,
    DateTime? expiresAt,
    DateTime? gracePeriodExpiresAt,
    DateTime? revokedAt,
    String? revocationReason,
    bool? autoRenewing,
    bool? isTrial,
    bool? isSandbox,
    int? quantity,
    bool? acknowledged,
    bool? consumed,
    bool? creditsGranted,
    String? accountToken,
    String? linkedKey,
    String? supersededBy,
    Map<String, Object?>? storeData,
    DateTime? updatedAt,
  }) => PurchaseRecord(
    key: key ?? this.key,
    aliases: aliases ?? this.aliases,
    userId: clearUserId ? null : (userId ?? this.userId),
    store: store,
    productId: productId ?? this.productId,
    storeProductId: storeProductId ?? this.storeProductId,
    type: type ?? this.type,
    state: state ?? this.state,
    transactionId: transactionId ?? this.transactionId,
    originalTransactionId: originalTransactionId ?? this.originalTransactionId,
    orderId: orderId ?? this.orderId,
    purchasedAt: purchasedAt ?? this.purchasedAt,
    expiresAt: expiresAt ?? this.expiresAt,
    gracePeriodExpiresAt: gracePeriodExpiresAt ?? this.gracePeriodExpiresAt,
    revokedAt: revokedAt ?? this.revokedAt,
    revocationReason: revocationReason ?? this.revocationReason,
    autoRenewing: autoRenewing ?? this.autoRenewing,
    isTrial: isTrial ?? this.isTrial,
    isSandbox: isSandbox ?? this.isSandbox,
    quantity: quantity ?? this.quantity,
    acknowledged: acknowledged ?? this.acknowledged,
    consumed: consumed ?? this.consumed,
    creditsGranted: creditsGranted ?? this.creditsGranted,
    accountToken: accountToken ?? this.accountToken,
    linkedKey: linkedKey ?? this.linkedKey,
    supersededBy: supersededBy ?? this.supersededBy,
    storeData: storeData ?? this.storeData,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  /// Merges a fresh store snapshot ([update]) into this persisted record,
  /// preserving server-side bookkeeping the store does not know about.
  PurchaseRecord mergeStoreUpdate(PurchaseRecord update) => PurchaseRecord(
    key: key,
    aliases: {...aliases, ...update.aliases, if (update.key != key) update.key},
    userId: userId ?? update.userId,
    store: store,
    productId: update.productId,
    storeProductId: update.storeProductId,
    type: update.type,
    state: update.state,
    transactionId: update.transactionId ?? transactionId,
    originalTransactionId: update.originalTransactionId ?? originalTransactionId,
    orderId: update.orderId ?? orderId,
    purchasedAt: purchasedAt.isBefore(update.purchasedAt)
        ? purchasedAt
        : update.purchasedAt,
    expiresAt: update.expiresAt ?? expiresAt,
    gracePeriodExpiresAt: update.gracePeriodExpiresAt,
    revokedAt: update.state == PurchaseState.revoked
        ? (update.revokedAt ?? revokedAt)
        : null,
    revocationReason: update.state == PurchaseState.revoked
        ? (update.revocationReason ?? revocationReason)
        : null,
    autoRenewing: update.autoRenewing,
    isTrial: update.isTrial,
    isSandbox: update.isSandbox,
    quantity: update.quantity,
    acknowledged: acknowledged || update.acknowledged,
    consumed: consumed || update.consumed,
    creditsGranted: creditsGranted || update.creditsGranted,
    accountToken: update.accountToken ?? accountToken,
    linkedKey: update.linkedKey ?? linkedKey,
    supersededBy: supersededBy ?? update.supersededBy,
    storeData: {...storeData, ...update.storeData},
    updatedAt: update.updatedAt,
  );

  Map<String, Object?> toJson() => {
    'key': key,
    'aliases': aliases.toList(),
    'user_id': userId,
    'store': store.wireName,
    'product_id': productId,
    'store_product_id': storeProductId,
    'type': type.wireName,
    'state': state.wireName,
    'transaction_id': transactionId,
    'original_transaction_id': originalTransactionId,
    'order_id': orderId,
    'purchased_at': _iso(purchasedAt),
    'expires_at': _iso(expiresAt),
    'grace_period_expires_at': _iso(gracePeriodExpiresAt),
    'revoked_at': _iso(revokedAt),
    'revocation_reason': revocationReason,
    'auto_renewing': autoRenewing,
    'is_trial': isTrial,
    'is_sandbox': isSandbox,
    'quantity': quantity,
    'acknowledged': acknowledged,
    'consumed': consumed,
    'credits_granted': creditsGranted,
    'account_token': accountToken,
    'linked_key': linkedKey,
    'superseded_by': supersededBy,
    'store_data': storeData,
    'updated_at': _iso(updatedAt),
  };

  factory PurchaseRecord.fromJson(Map<String, Object?> j) => PurchaseRecord(
    key: j['key'] as String,
    aliases: {...((j['aliases'] as List?) ?? const []).cast<String>()},
    userId: j['user_id'] as String?,
    store: IapStore.fromWire(j['store'] as String),
    productId: j['product_id'] as String,
    storeProductId: j['store_product_id'] as String,
    type: ProductType.fromWire(j['type'] as String),
    state: PurchaseState.fromWire(j['state'] as String),
    transactionId: j['transaction_id'] as String?,
    originalTransactionId: j['original_transaction_id'] as String?,
    orderId: j['order_id'] as String?,
    purchasedAt: DateTime.parse(j['purchased_at'] as String),
    expiresAt: _parse(j['expires_at']),
    gracePeriodExpiresAt: _parse(j['grace_period_expires_at']),
    revokedAt: _parse(j['revoked_at']),
    revocationReason: j['revocation_reason'] as String?,
    autoRenewing: (j['auto_renewing'] as bool?) ?? false,
    isTrial: (j['is_trial'] as bool?) ?? false,
    isSandbox: (j['is_sandbox'] as bool?) ?? false,
    quantity: (j['quantity'] as num?)?.toInt() ?? 1,
    acknowledged: (j['acknowledged'] as bool?) ?? false,
    consumed: (j['consumed'] as bool?) ?? false,
    creditsGranted: (j['credits_granted'] as bool?) ?? false,
    accountToken: j['account_token'] as String?,
    linkedKey: j['linked_key'] as String?,
    supersededBy: j['superseded_by'] as String?,
    storeData: ((j['store_data'] as Map?) ?? const {}).cast<String, Object?>(),
    updatedAt: DateTime.parse(j['updated_at'] as String),
  );

  @override
  String toString() =>
      'PurchaseRecord($key, user=$userId, product=$productId, state=${state.wireName}, expires=$expiresAt)';
}

String? _iso(DateTime? d) => d?.toUtc().toIso8601String();
DateTime? _parse(Object? v) => v == null ? null : DateTime.parse(v as String);

/// An immutable credit-ledger movement. Balances are the sum of entries.
@immutable
class LedgerEntry {
  const LedgerEntry({
    required this.id,
    required this.userId,
    required this.currency,
    required this.amount,
    required this.createdAt,
    required this.reason,
    this.purchaseKey,
  });

  /// Idempotency key – applying the same id twice is a no-op.
  final String id;
  final String userId;
  final String currency;

  /// Positive = credit, negative = debit.
  final int amount;
  final DateTime createdAt;

  /// `purchase`, `revocation`, `spend`, `adjustment`, ...
  final String reason;
  final String? purchaseKey;

  Map<String, Object?> toJson() => {
    'id': id,
    'user_id': userId,
    'currency': currency,
    'amount': amount,
    'created_at': _iso(createdAt),
    'reason': reason,
    'purchase_key': purchaseKey,
  };

  factory LedgerEntry.fromJson(Map<String, Object?> j) => LedgerEntry(
    id: j['id'] as String,
    userId: j['user_id'] as String,
    currency: j['currency'] as String,
    amount: (j['amount'] as num).toInt(),
    createdAt: DateTime.parse(j['created_at'] as String),
    reason: j['reason'] as String,
    purchaseKey: j['purchase_key'] as String?,
  );
}

/// A Paystack checkout initialized by the server, so that later verification
/// can check the transaction belongs to the caller and matches the product
/// and price the server asked for.
@immutable
class CheckoutSession {
  const CheckoutSession({
    required this.reference,
    required this.userId,
    required this.productId,
    required this.quantity,
    required this.email,
    required this.createdAt,
    this.amount,
    this.currency,
    this.planCode,
  });

  final String reference;
  final String userId;
  final String productId;
  final int quantity;
  final String email;
  final DateTime createdAt;

  /// Expected amount (lowest unit) for one-time payments.
  final int? amount;
  final String? currency;

  /// Expected plan for subscriptions.
  final String? planCode;

  Map<String, Object?> toJson() => {
    'reference': reference,
    'user_id': userId,
    'product_id': productId,
    'quantity': quantity,
    'email': email,
    'created_at': _iso(createdAt),
    'amount': amount,
    'currency': currency,
    'plan_code': planCode,
  };

  factory CheckoutSession.fromJson(Map<String, Object?> j) => CheckoutSession(
    reference: j['reference'] as String,
    userId: j['user_id'] as String,
    productId: j['product_id'] as String,
    quantity: (j['quantity'] as num).toInt(),
    email: j['email'] as String,
    createdAt: DateTime.parse(j['created_at'] as String),
    amount: (j['amount'] as num?)?.toInt(),
    currency: j['currency'] as String?,
    planCode: j['plan_code'] as String?,
  );
}
