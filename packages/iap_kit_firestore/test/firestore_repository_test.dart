import 'dart:async';
import 'dart:io';

import 'package:google_cloud_firestore/google_cloud_firestore.dart';
import 'package:iap_kit_firestore/iap_kit_firestore.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:test/test.dart';

void main() {
  void registerRepositoryTests(String label, IapRepository Function() createRepo) {
    group(label, () {
      late IapRepository repo;
      late DateTime now;

      setUp(() {
        now = DateTime.utc(2026, 12, 10, 12, 0);
        repo = createRepo();
      });

      test('purchase CRUD, alias array-contains-any & user queries', () async {
        final rec = PurchaseRecord(
          key: 'google_play:tok/with:slashes',
          aliases: const {'google_play:alias_a', 'google_play:alias_b'},
          userId: 'user/fs/1',
          store: IapStore.googlePlay,
          productId: 'pro_monthly',
          storeProductId: 'pro_sub',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          autoRenewing: true,
          updatedAt: now,
        );
        await repo.upsertPurchase(rec);

        expect(
          (await repo.findPurchase('google_play:tok/with:slashes'))?.productId,
          'pro_monthly',
        );
        expect(
          (await repo.findPurchaseByAnyKey(['nope', 'google_play:alias_b']))
              ?.key,
          'google_play:tok/with:slashes',
        );
        expect(await repo.purchasesForUser('user/fs/1'), hasLength(1));

        await repo.upsertPurchase(
          rec.copyWith(aliases: const {'google_play:alias_c'}),
        );
        expect(
          await repo.findPurchaseByAnyKey(['google_play:alias_a']),
          isNull,
        );
        expect(
          (await repo.findPurchaseByAnyKey(['google_play:alias_c']))?.key,
          'google_play:tok/with:slashes',
        );
      });

      test('ledger apply is transactional, idempotent, and checks balance', () async {
        final credit = LedgerEntry(
          id: 'fs-credit-1',
          userId: 'u-fs-bal',
          currency: 'coins',
          amount: 100,
          createdAt: now,
          reason: 'purchase',
        );
        final results = await Future.wait([
          for (var i = 0; i < 6; i++) repo.applyLedgerEntry(credit),
        ]);
        expect(results.where((r) => r), hasLength(1));
        expect((await repo.balances('u-fs-bal'))['coins'], 100);

        await expectLater(
          repo.applyLedgerEntry(
            LedgerEntry(
              id: 'fs-overspend',
              userId: 'u-fs-bal',
              currency: 'coins',
              amount: -200,
              createdAt: now,
              reason: 'spend',
            ),
          ),
          throwsA(isA<InsufficientCreditsException>()),
        );
        expect((await repo.balances('u-fs-bal'))['coins'], 100);

        expect(
          await repo.applyLedgerEntry(
            LedgerEntry(
              id: 'fs-clawback',
              userId: 'u-fs-bal',
              currency: 'coins',
              amount: -150,
              createdAt: now,
              reason: 'revocation',
            ),
            allowNegativeBalance: true,
          ),
          isTrue,
        );
        expect((await repo.balances('u-fs-bal'))['coins'], -50);
      });

      test('event deduplication & checkout sessions', () async {
        final results = await Future.wait([
          for (var i = 0; i < 6; i++)
            repo.tryMarkEventProcessed('evt-fs-1', type: 'DID_RENEW'),
        ]);
        expect(results.where((r) => r), hasLength(1));
        expect(await repo.isEventProcessed('evt-fs-1'), isTrue);

        final session = CheckoutSession(
          reference: 'ref-fs-1',
          userId: 'u1',
          productId: 'coins_100',
          quantity: 3,
          email: 'u1@example.com',
          createdAt: now,
          amount: 150000,
          currency: 'NGN',
        );
        await repo.saveCheckoutSession(session);
        expect((await repo.findCheckoutSession('ref-fs-1'))?.quantity, 3);
      });
    });
  }

  registerRepositoryTests(
    'FirestoreIapRepository (fake driver)',
    () => FirestoreIapRepository.withDriver(_InMemoryFirestoreDriver()),
  );

  final emulatorHost = Platform.environment['FIRESTORE_EMULATOR_HOST'];
  if (emulatorHost != null && emulatorHost.isNotEmpty) {
    final prefix = 'iap_test_${DateTime.now().millisecondsSinceEpoch}_';
    final firestore = Firestore(
      settings: const Settings(projectId: 'iap-kit-test'),
    );
    registerRepositoryTests(
      'FirestoreIapRepository (emulator)',
      () => FirestoreIapRepository(firestore, collectionPrefix: prefix),
    );
  }
}

class _InMemoryFirestoreDriver implements FirestoreDriver {
  final Map<String, Map<String, Map<String, Object?>>> _cols = {};
  Future<void> _txTail = Future.value();

  Map<String, Map<String, Object?>> _col(String name) =>
      _cols.putIfAbsent(name, () => {});

  static Map<String, Object?> _clone(Map<String, Object?> src) => {
    for (final e in src.entries)
      e.key: e.value is Map
          ? _clone((e.value as Map).cast<String, Object?>())
          : e.value is List
              ? List<Object?>.from(e.value as List)
              : e.value,
  };

  @override
  Future<Map<String, Object?>?> getDoc(String collection, String docId) async {
    final d = _col(collection)[docId];
    return d == null ? null : _clone(d);
  }

  @override
  Future<void> setDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  ) async {
    _col(collection)[docId] = _clone(data);
  }

  @override
  Future<bool> createDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  ) async {
    final c = _col(collection);
    if (c.containsKey(docId)) return false;
    c[docId] = _clone(data);
    return true;
  }

  @override
  Future<List<Map<String, Object?>>> queryEquals(
    String collection,
    String field,
    Object value,
  ) async {
    return [
      for (final d in _col(collection).values)
        if (d[field] == value) _clone(d),
    ];
  }

  @override
  Future<List<Map<String, Object?>>> queryArrayContainsAny(
    String collection,
    String field,
    List<Object> values, {
    int? limit,
  }) async {
    final out = <Map<String, Object?>>[];
    final wanted = values.toSet();
    for (final d in _col(collection).values) {
      final arr = d[field];
      if (arr is List && arr.any(wanted.contains)) {
        out.add(_clone(d));
        if (limit != null && out.length >= limit) break;
      }
    }
    return out;
  }

  @override
  Future<T> runTransaction<T>(Future<T> Function(FirestoreTx tx) fn) {
    final completer = Completer<T>();
    _txTail = _txTail.then((_) async {
      final pendingWrites = <void Function()>[];
      final tx = _FakeFirestoreTx(this, pendingWrites);
      try {
        final result = await fn(tx);
        for (final apply in pendingWrites) {
          apply();
        }
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

class _FakeFirestoreTx implements FirestoreTx {
  _FakeFirestoreTx(this._driver, this._pendingWrites);

  final _InMemoryFirestoreDriver _driver;
  final List<void Function()> _pendingWrites;
  bool _wrote = false;

  @override
  Future<Map<String, Object?>?> getDoc(String collection, String docId) async {
    if (_wrote) {
      throw StateError('Firestore transactions require all reads before writes.');
    }
    return _driver.getDoc(collection, docId);
  }

  @override
  void setDoc(String collection, String docId, Map<String, Object?> data) {
    _wrote = true;
    final copy = _InMemoryFirestoreDriver._clone(data);
    _pendingWrites.add(() => _driver._col(collection)[docId] = copy);
  }

  @override
  void createDoc(String collection, String docId, Map<String, Object?> data) {
    _wrote = true;
    final copy = _InMemoryFirestoreDriver._clone(data);
    _pendingWrites.add(() {
      final col = _driver._col(collection);
      if (col.containsKey(docId)) {
        throw StateError('Document $collection/$docId already exists.');
      }
      col[docId] = copy;
    });
  }
}
