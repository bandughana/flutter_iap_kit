import 'dart:io';

import 'package:iap_kit_postgres/iap_kit_postgres.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

void main() {
  test('IapPostgresSchema validates SQL identifiers', () {
    expect(
      () => IapPostgresSchema(schema: 'public; DROP TABLE x'),
      throwsArgumentError,
    );
    expect(
      () => IapPostgresSchema(tablePrefix: '1bad'),
      throwsArgumentError,
    );
    final schema = IapPostgresSchema(schema: 'billing', tablePrefix: 'app_');
    expect(schema.purchasesTable, '"billing"."app_purchases"');
    expect(schema.ddl, contains('CREATE TABLE IF NOT EXISTS'));
  });

  final pgUrl = Platform.environment['IAP_KIT_PG_URL'];
  group('PostgresIapRepository integration', () {
    late Pool<void> pool;
    late PostgresIapRepository repo;

    setUpAll(() async {
      pool = Pool.withUrl(pgUrl!);
      repo = PostgresIapRepository(
        pool,
        schema: IapPostgresSchema(tablePrefix: 'iap_test_'),
      );
      await repo.migrate();
      // Clean slate across runs
      await pool.execute(
        'TRUNCATE ${repo.schema.purchaseKeysTable}, ${repo.schema.purchasesTable}, '
        '${repo.schema.ledgerTable}, ${repo.schema.balancesTable}, '
        '${repo.schema.eventsTable}, ${repo.schema.checkoutsTable}',
      );
    });

    tearDownAll(() async {
      await pool.close();
    });

    test('purchase CRUD, alias lookup & user listing', () async {
      final now = DateTime.utc(2026, 12, 10, 12, 0);
      final rec = PurchaseRecord(
        key: 'paystack:ref_pg_1',
        aliases: const {'paystack:sub:SUB_PG_1', 'paystack:customer_plan:C1:P1'},
        userId: 'user_pg_1',
        store: IapStore.paystack,
        productId: 'pro_monthly',
        storeProductId: 'pro_monthly',
        type: ProductType.subscription,
        state: PurchaseState.active,
        purchasedAt: now,
        expiresAt: now.add(const Duration(days: 30)),
        autoRenewing: true,
        updatedAt: now,
      );
      await repo.upsertPurchase(rec);

      expect((await repo.findPurchase('paystack:ref_pg_1'))?.userId, 'user_pg_1');
      expect(
        (await repo.findPurchaseByAnyKey(['missing', 'paystack:sub:SUB_PG_1']))
            ?.key,
        'paystack:ref_pg_1',
      );
      expect(await repo.purchasesForUser('user_pg_1'), hasLength(1));

      // Updating aliases replaces stale ones cleanly
      await repo.upsertPurchase(
        rec.copyWith(
          aliases: const {'paystack:sub:SUB_PG_2'},
          state: PurchaseState.expired,
          updatedAt: now.add(const Duration(minutes: 1)),
        ),
      );
      expect(
        await repo.findPurchaseByAnyKey(['paystack:sub:SUB_PG_1']),
        isNull,
      );
      expect(
        (await repo.findPurchaseByAnyKey(['paystack:sub:SUB_PG_2']))?.state,
        PurchaseState.expired,
      );
    });

    test('concurrent ledger entries are atomic and idempotent', () async {
      final now = DateTime.utc(2026, 12, 10, 12, 0);
      final credit = LedgerEntry(
        id: 'pg-grant-1',
        userId: 'user_ledger',
        currency: 'coins',
        amount: 100,
        createdAt: now,
        reason: 'purchase',
      );

      final results = await Future.wait([
        for (var i = 0; i < 10; i++) repo.applyLedgerEntry(credit),
      ]);
      expect(results.where((r) => r), hasLength(1));
      expect((await repo.balances('user_ledger'))['coins'], 100);

      // Overspend throws InsufficientCreditsException and leaves balance intact
      await expectLater(
        repo.applyLedgerEntry(
          LedgerEntry(
            id: 'pg-spend-too-much',
            userId: 'user_ledger',
            currency: 'coins',
            amount: -150,
            createdAt: now,
            reason: 'spend',
          ),
        ),
        throwsA(isA<InsufficientCreditsException>()),
      );
      expect((await repo.balances('user_ledger'))['coins'], 100);

      // Negative allowed (clawback)
      expect(
        await repo.applyLedgerEntry(
          LedgerEntry(
            id: 'pg-clawback',
            userId: 'user_ledger',
            currency: 'coins',
            amount: -150,
            createdAt: now,
            reason: 'revocation',
          ),
          allowNegativeBalance: true,
        ),
        isTrue,
      );
      expect((await repo.balances('user_ledger'))['coins'], -50);
    });

    test('events deduplicate atomically & checkout sessions round-trip', () async {
      final results = await Future.wait([
        for (var i = 0; i < 8; i++)
          repo.tryMarkEventProcessed('evt-pg-1', type: 'DID_RENEW'),
      ]);
      expect(results.where((r) => r), hasLength(1));
      expect(await repo.isEventProcessed('evt-pg-1'), isTrue);

      final session = CheckoutSession(
        reference: 'ref-pg-chk',
        userId: 'u-chk',
        productId: 'coins_100',
        quantity: 2,
        email: 'a@b.com',
        createdAt: DateTime.utc(2026, 12, 10, 12, 0),
        amount: 100000,
        currency: 'NGN',
      );
      await repo.saveCheckoutSession(session);
      final loaded = await repo.findCheckoutSession('ref-pg-chk');
      expect(loaded?.amount, 100000);
      expect(loaded?.quantity, 2);
    });
  }, skip: pgUrl == null ? 'Set IAP_KIT_PG_URL to run Postgres tests' : null);
}
