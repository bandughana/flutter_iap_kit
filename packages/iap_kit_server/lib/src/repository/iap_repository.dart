import '../model/records.dart';

/// Thrown by [IapRepository.applyLedgerEntry] when a debit would make the
/// balance negative.
class InsufficientCreditsException implements Exception {
  InsufficientCreditsException(this.currency, this.balance, this.requested);
  final String currency;
  final int balance;
  final int requested;
  @override
  String toString() =>
      'InsufficientCreditsException($currency: balance $balance < $requested)';
}

/// Persistence port. Implementations: [InMemoryIapRepository] (tests/dev),
/// `iap_kit_firestore`, `iap_kit_postgres`, `iap_kit_serverpod`.
///
/// Contract requirements for implementers:
/// * [findPurchaseByAnyKey] matches either the record key or any alias.
/// * [upsertPurchase] replaces the record stored under `record.key` and
///   (re)indexes all aliases.
/// * [applyLedgerEntry] must be atomic and idempotent on `entry.id`.
/// * [tryMarkEventProcessed] must be atomic (insert-if-absent).
abstract interface class IapRepository {
  Future<PurchaseRecord?> findPurchase(String key);

  Future<PurchaseRecord?> findPurchaseByAnyKey(Iterable<String> keys);

  Future<List<PurchaseRecord>> purchasesForUser(String userId);

  Future<void> upsertPurchase(PurchaseRecord record);

  /// Returns false (and changes nothing) if an entry with `entry.id` already
  /// exists. Throws [InsufficientCreditsException] when a debit would drive
  /// the balance below zero and [allowNegativeBalance] is false.
  Future<bool> applyLedgerEntry(
    LedgerEntry entry, {
    bool allowNegativeBalance = false,
  });

  Future<Map<String, int>> balances(String userId);

  Future<bool> isEventProcessed(String eventId);

  /// Records [eventId] as processed. Returns false if it already was.
  Future<bool> tryMarkEventProcessed(String eventId, {String? type});

  Future<void> saveCheckoutSession(CheckoutSession session);

  Future<CheckoutSession?> findCheckoutSession(String reference);
}

/// Non-persistent implementation for tests, examples and local development.
class InMemoryIapRepository implements IapRepository {
  final _purchases = <String, PurchaseRecord>{};
  final _aliasIndex = <String, String>{};
  final _ledger = <String, LedgerEntry>{};
  final _events = <String>{};
  final _checkouts = <String, CheckoutSession>{};

  Iterable<PurchaseRecord> get allPurchases => _purchases.values;
  Iterable<LedgerEntry> get ledger => _ledger.values;

  @override
  Future<PurchaseRecord?> findPurchase(String key) async => _purchases[key];

  @override
  Future<PurchaseRecord?> findPurchaseByAnyKey(Iterable<String> keys) async {
    for (final k in keys) {
      final hit = _purchases[k] ?? _purchases[_aliasIndex[k]];
      if (hit != null) return hit;
    }
    return null;
  }

  @override
  Future<List<PurchaseRecord>> purchasesForUser(String userId) async =>
      _purchases.values.where((p) => p.userId == userId).toList();

  @override
  Future<void> upsertPurchase(PurchaseRecord record) async {
    _purchases[record.key] = record;
    for (final a in record.aliases) {
      _aliasIndex[a] = record.key;
    }
  }

  @override
  Future<bool> applyLedgerEntry(
    LedgerEntry entry, {
    bool allowNegativeBalance = false,
  }) async {
    if (_ledger.containsKey(entry.id)) return false;
    if (entry.amount < 0 && !allowNegativeBalance) {
      final balance = (await balances(entry.userId))[entry.currency] ?? 0;
      if (balance + entry.amount < 0) {
        throw InsufficientCreditsException(
          entry.currency,
          balance,
          -entry.amount,
        );
      }
    }
    _ledger[entry.id] = entry;
    return true;
  }

  @override
  Future<Map<String, int>> balances(String userId) async {
    final out = <String, int>{};
    for (final e in _ledger.values.where((e) => e.userId == userId)) {
      out[e.currency] = (out[e.currency] ?? 0) + e.amount;
    }
    return out;
  }

  @override
  Future<bool> isEventProcessed(String eventId) async =>
      _events.contains(eventId);

  @override
  Future<bool> tryMarkEventProcessed(String eventId, {String? type}) async =>
      _events.add(eventId);

  @override
  Future<void> saveCheckoutSession(CheckoutSession session) async =>
      _checkouts[session.reference] = session;

  @override
  Future<CheckoutSession?> findCheckoutSession(String reference) async =>
      _checkouts[reference];
}
