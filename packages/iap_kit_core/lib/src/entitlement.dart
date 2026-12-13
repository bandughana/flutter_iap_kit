import 'package:meta/meta.dart';

import 'store.dart';

/// Normalized lifecycle state of a purchase/subscription across stores.
///
/// | iap_kit         | App Store (status / fields)        | Google Play (subscriptionState / purchaseState) | Paystack (subscription.status) |
/// |-----------------|------------------------------------|-------------------------------------------------|--------------------------------|
/// | pending         | (Ask to Buy / deferred)            | PENDING, purchaseState=2                        | transaction not yet success    |
/// | active          | 1 Active                           | ACTIVE, CANCELED(before expiry), purchased      | active, non-renewing           |
/// | inGracePeriod   | 4 Billing Grace Period             | IN_GRACE_PERIOD                                 | attention (until next_payment) |
/// | onHold          | 3 Billing Retry                    | ON_HOLD                                         | attention (after period end)   |
/// | paused          | –                                  | PAUSED                                          | –                              |
/// | expired         | 2 Expired                          | EXPIRED, PENDING_PURCHASE_CANCELED              | completed, cancelled           |
/// | revoked         | 5 Revoked / revocationDate set     | voided purchase / purchaseState=1 / refunded    | refund.processed / reversed    |
enum PurchaseState {
  pending('pending'),
  active('active'),
  inGracePeriod('in_grace_period'),
  onHold('on_hold'),
  paused('paused'),
  expired('expired'),
  revoked('revoked');

  const PurchaseState(this.wireName);
  final String wireName;

  /// Whether the user should currently have access.
  ///
  /// Grace period grants access per both Apple and Google guidance. Billing
  /// retry / account hold must NOT grant access.
  bool get grantsAccess =>
      this == PurchaseState.active || this == PurchaseState.inGracePeriod;

  static PurchaseState fromWire(String value) => PurchaseState.values
      .firstWhere(
        (s) => s.wireName == value,
        orElse: () => throw FormatException('Unknown PurchaseState "$value"'),
      );
}

/// Access to a feature, derived server-side from verified purchases.
@immutable
class Entitlement {
  const Entitlement({
    required this.id,
    required this.isActive,
    required this.state,
    required this.productId,
    required this.store,
    this.expiresAt,
    this.gracePeriodExpiresAt,
    this.willRenew = false,
    this.isSandbox = false,
    this.purchasedAt,
  });

  final String id;
  final bool isActive;
  final PurchaseState state;

  /// Catalog product id that granted this entitlement.
  final String productId;
  final IapStore store;

  /// Null for lifetime (non-consumable) entitlements.
  final DateTime? expiresAt;
  final DateTime? gracePeriodExpiresAt;
  final bool willRenew;
  final bool isSandbox;
  final DateTime? purchasedAt;

  bool get isLifetime => expiresAt == null;

  Map<String, Object?> toJson() => {
    'id': id,
    'is_active': isActive,
    'state': state.wireName,
    'product_id': productId,
    'store': store.wireName,
    if (expiresAt != null) 'expires_at': expiresAt!.toUtc().toIso8601String(),
    if (gracePeriodExpiresAt != null)
      'grace_period_expires_at': gracePeriodExpiresAt!
          .toUtc()
          .toIso8601String(),
    'will_renew': willRenew,
    'is_sandbox': isSandbox,
    if (purchasedAt != null)
      'purchased_at': purchasedAt!.toUtc().toIso8601String(),
  };

  factory Entitlement.fromJson(Map<String, Object?> json) => Entitlement(
    id: json['id'] as String,
    isActive: json['is_active'] as bool,
    state: PurchaseState.fromWire(json['state'] as String),
    productId: json['product_id'] as String,
    store: IapStore.fromWire(json['store'] as String),
    expiresAt: _date(json['expires_at']),
    gracePeriodExpiresAt: _date(json['grace_period_expires_at']),
    willRenew: (json['will_renew'] as bool?) ?? false,
    isSandbox: (json['is_sandbox'] as bool?) ?? false,
    purchasedAt: _date(json['purchased_at']),
  );
}

/// Everything a client needs to gate features.
@immutable
class EntitlementSnapshot {
  const EntitlementSnapshot({
    required this.userId,
    required this.entitlements,
    required this.balances,
    required this.generatedAt,
  });

  EntitlementSnapshot.empty(this.userId)
    : entitlements = const [],
      balances = const {},
      generatedAt = DateTime.now().toUtc();

  final String userId;

  /// One entry per entitlement id (the "best" grant wins).
  final List<Entitlement> entitlements;

  /// Consumable credit balances, e.g. `{'coins': 250}`.
  final Map<String, int> balances;
  final DateTime generatedAt;

  Entitlement? operator [](String entitlementId) {
    for (final e in entitlements) {
      if (e.id == entitlementId) return e;
    }
    return null;
  }

  bool isActive(String entitlementId) => this[entitlementId]?.isActive ?? false;

  int balance(String currency) => balances[currency] ?? 0;

  Set<String> get activeEntitlementIds => {
    for (final e in entitlements)
      if (e.isActive) e.id,
  };

  Map<String, Object?> toJson() => {
    'user_id': userId,
    'entitlements': [for (final e in entitlements) e.toJson()],
    'balances': balances,
    'generated_at': generatedAt.toUtc().toIso8601String(),
  };

  factory EntitlementSnapshot.fromJson(Map<String, Object?> json) =>
      EntitlementSnapshot(
        userId: json['user_id'] as String,
        entitlements: [
          for (final e in (json['entitlements'] as List? ?? const []))
            Entitlement.fromJson((e as Map).cast<String, Object?>()),
        ],
        balances: {
          for (final MapEntry(:key, :value)
              in ((json['balances'] as Map?) ?? const {}).entries)
            key as String: (value as num).toInt(),
        },
        generatedAt: DateTime.parse(json['generated_at'] as String),
      );
}

DateTime? _date(Object? v) => v == null ? null : DateTime.parse(v as String);
