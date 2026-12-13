import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:google_cloud_firestore/google_cloud_firestore.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:meta/meta.dart';

import 'firestore_driver.dart';

/// Firestore-backed [IapRepository] using `package:google_cloud_firestore`.
///
/// Collections (with configurable [collectionPrefix], default `iap_`):
/// * `${collectionPrefix}purchases`
/// * `${collectionPrefix}ledger`
/// * `${collectionPrefix}balances`
/// * `${collectionPrefix}events` (with optional TTL `expire_at` timestamp)
/// * `${collectionPrefix}checkouts`
class FirestoreIapRepository implements IapRepository {
  FirestoreIapRepository(
    Firestore firestore, {
    String collectionPrefix = 'iap_',
    Duration? eventTtl = const Duration(days: 30),
    DateTime Function()? clock,
  }) : this.withDriver(
         GoogleCloudFirestoreDriver(firestore),
         collectionPrefix: collectionPrefix,
         eventTtl: eventTtl,
         clock: clock,
       );

  @visibleForTesting
  FirestoreIapRepository.withDriver(
    this._driver, {
    this.collectionPrefix = 'iap_',
    this.eventTtl = const Duration(days: 30),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final FirestoreDriver _driver;
  final String collectionPrefix;

  /// Optional TTL written to `expire_at` in the events collection so Firestore
  /// TTL policies can automatically clean up old deduplication markers.
  final Duration? eventTtl;
  final DateTime Function() _clock;

  String get purchasesCollection => '${collectionPrefix}purchases';
  String get ledgerCollection => '${collectionPrefix}ledger';
  String get balancesCollection => '${collectionPrefix}balances';
  String get eventsCollection => '${collectionPrefix}events';
  String get checkoutsCollection => '${collectionPrefix}checkouts';

  /// SHA-256 hex document id so store keys/tokens containing `/`, `:`, or `.`
  /// are always valid Firestore document IDs.
  static String docIdFor(String key) =>
      sha256.convert(utf8.encode(key)).toString();

  @override
  Future<PurchaseRecord?> findPurchase(String key) async {
    final doc = await _driver.getDoc(purchasesCollection, docIdFor(key));
    if (doc == null) return null;
    return PurchaseRecord.fromJson(doc);
  }

  @override
  Future<PurchaseRecord?> findPurchaseByAnyKey(Iterable<String> keys) async {
    final unique = keys.toSet().toList();
    if (unique.isEmpty) return null;

    // Fast path: check direct primary doc id on the first key.
    final direct = await findPurchase(unique.first);
    if (direct != null) return direct;

    // Firestore array-contains-any supports up to 30 values per query.
    for (var i = 0; i < unique.length; i += 30) {
      final chunk = unique.sublist(
        i,
        i + 30 > unique.length ? unique.length : i + 30,
      );
      final hits = await _driver.queryArrayContainsAny(
        purchasesCollection,
        'all_keys',
        chunk,
        limit: 1,
      );
      if (hits.isNotEmpty) {
        return PurchaseRecord.fromJson(hits.first);
      }
    }
    return null;
  }

  @override
  Future<List<PurchaseRecord>> purchasesForUser(String userId) async {
    final docs = await _driver.queryEquals(
      purchasesCollection,
      'user_id',
      userId,
    );
    return [for (final d in docs) PurchaseRecord.fromJson(d)];
  }

  @override
  Future<void> upsertPurchase(PurchaseRecord record) async {
    final data = record.toJson();
    data['all_keys'] = record.allKeys.toList();
    await _driver.setDoc(purchasesCollection, docIdFor(record.key), data);
  }

  @override
  Future<bool> applyLedgerEntry(
    LedgerEntry entry, {
    bool allowNegativeBalance = false,
  }) {
    final ledgerDocId = docIdFor(entry.id);
    final balanceDocId = docIdFor(entry.userId);
    return _driver.runTransaction((tx) async {
      // Firestore requires ALL reads to execute before ANY writes.
      final existingEntry = await tx.getDoc(ledgerCollection, ledgerDocId);
      final balanceDoc = await tx.getDoc(balancesCollection, balanceDocId);

      if (existingEntry != null) {
        return false;
      }

      final rawBalances =
          (balanceDoc?['balances'] as Map?)?.cast<String, Object?>() ?? const {};
      final balances = <String, int>{
        for (final e in rawBalances.entries) e.key: (e.value as num).toInt(),
      };
      final current = balances[entry.currency] ?? 0;
      final next = current + entry.amount;
      if (next < 0 && !allowNegativeBalance) {
        throw InsufficientCreditsException(
          entry.currency,
          current,
          -entry.amount,
        );
      }
      balances[entry.currency] = next;

      tx.createDoc(ledgerCollection, ledgerDocId, entry.toJson());
      tx.setDoc(balancesCollection, balanceDocId, {
        'user_id': entry.userId,
        'balances': balances,
        'updated_at': _clock().toUtc().toIso8601String(),
      });
      return true;
    });
  }

  @override
  Future<Map<String, int>> balances(String userId) async {
    final doc = await _driver.getDoc(balancesCollection, docIdFor(userId));
    if (doc == null) return const {};
    final raw = (doc['balances'] as Map?) ?? const {};
    return {
      for (final e in raw.entries) e.key as String: (e.value as num).toInt(),
    };
  }

  @override
  Future<bool> isEventProcessed(String eventId) async {
    final doc = await _driver.getDoc(eventsCollection, docIdFor(eventId));
    return doc != null;
  }

  @override
  Future<bool> tryMarkEventProcessed(String eventId, {String? type}) {
    final now = _clock().toUtc();
    return _driver.createDoc(eventsCollection, docIdFor(eventId), {
      'event_id': eventId,
      'type': ?type,
      'processed_at': now.toIso8601String(),
      if (eventTtl != null) 'expire_at': now.add(eventTtl!),
    });
  }

  @override
  Future<void> saveCheckoutSession(CheckoutSession session) =>
      _driver.setDoc(
        checkoutsCollection,
        docIdFor(session.reference),
        session.toJson(),
      );

  @override
  Future<CheckoutSession?> findCheckoutSession(String reference) async {
    final doc = await _driver.getDoc(checkoutsCollection, docIdFor(reference));
    if (doc == null) return null;
    return CheckoutSession.fromJson(doc);
  }
}
