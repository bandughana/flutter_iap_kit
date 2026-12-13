import 'package:iap_kit_core/iap_kit_core.dart';

import '../model/records.dart';

/// Derives [Entitlement]s from a user's purchase records.
class EntitlementEngine {
  const EntitlementEngine({
    required this.catalog,
    this.expiryLeeway = const Duration(seconds: 60),
  });

  final ProductCatalog catalog;

  /// Tolerance for clock skew / slightly late renewal processing.
  final Duration expiryLeeway;

  EntitlementSnapshot snapshot({
    required String userId,
    required Iterable<PurchaseRecord> purchases,
    required Map<String, int> balances,
    required DateTime now,
  }) {
    final best = <String, Entitlement>{};
    for (final record in purchases) {
      if (record.type == ProductType.consumable) continue;
      final product = catalog.byId(record.productId);
      if (product == null) continue;
      final state = record.effectiveState(now, leeway: expiryLeeway);
      final active = state.grantsAccess;
      for (final id in product.entitlements) {
        final candidate = Entitlement(
          id: id,
          isActive: active,
          state: state,
          productId: product.id,
          store: record.store,
          expiresAt: record.type == ProductType.subscription
              ? record.expiresAt
              : null,
          gracePeriodExpiresAt: state == PurchaseState.inGracePeriod
              ? record.gracePeriodExpiresAt
              : null,
          willRenew: active && record.autoRenewing,
          isSandbox: record.isSandbox,
          purchasedAt: record.purchasedAt,
        );
        final current = best[id];
        if (current == null || _better(candidate, current)) {
          best[id] = candidate;
        }
      }
    }
    final list = best.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    return EntitlementSnapshot(
      userId: userId,
      entitlements: list,
      balances: Map.unmodifiable(balances),
      generatedAt: now.toUtc(),
    );
  }

  /// Active beats inactive; lifetime beats expiring; later expiry wins; for
  /// inactive ones the most recent purchase wins.
  static bool _better(Entitlement a, Entitlement b) {
    if (a.isActive != b.isActive) return a.isActive;
    if (a.isActive) {
      if (a.isLifetime != b.isLifetime) return a.isLifetime;
      if (a.isLifetime) return false;
      return a.expiresAt!.isAfter(b.expiresAt!);
    }
    final ad = a.expiresAt ?? a.purchasedAt;
    final bd = b.expiresAt ?? b.purchasedAt;
    if (ad == null) return false;
    if (bd == null) return true;
    return ad.isAfter(bd);
  }
}
