import 'dart:convert';
import 'dart:typed_data';

import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:test/test.dart';

void main() {
  final catalog = ProductCatalog([
    const ProductDefinition(
      id: 'pro_monthly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.monthly',
      googlePlayProductId: 'play_pro_monthly',
    ),
    const ProductDefinition(
      id: 'pro_lifetime',
      type: ProductType.nonConsumable,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.lifetime',
      googlePlayProductId: 'play_pro_lifetime',
    ),
    const ProductDefinition(
      id: 'coins_100',
      type: ProductType.consumable,
      credits: CreditGrant(currency: 'coins', amount: 100),
      appStoreProductId: 'ios.coins.100',
      googlePlayProductId: 'play_coins_100',
    ),
  ]);

  group('EntitlementEngine', () {
    final now = DateTime.utc(2026, 12, 10, 12, 0);
    final engine = EntitlementEngine(
      catalog: catalog,
      expiryLeeway: const Duration(seconds: 60),
    );

    PurchaseRecord makeRecord({
      required String key,
      required String productId,
      required ProductType type,
      required PurchaseState state,
      DateTime? expiresAt,
      DateTime? gracePeriodExpiresAt,
      DateTime? revokedAt,
      String? supersededBy,
    }) => PurchaseRecord(
      key: key,
      userId: 'u1',
      store: IapStore.appStore,
      productId: productId,
      storeProductId: productId,
      type: type,
      state: state,
      purchasedAt: now.subtract(const Duration(days: 5)),
      expiresAt: expiresAt,
      gracePeriodExpiresAt: gracePeriodExpiresAt,
      revokedAt: revokedAt,
      supersededBy: supersededBy,
      autoRenewing: state == PurchaseState.active,
      updatedAt: now,
    );

    test('prioritizes active, lifetime, and later expiry; enforces leeway', () {
      final snap = engine.snapshot(
        userId: 'u1',
        balances: const {'coins': 42},
        now: now,
        purchases: [
          makeRecord(
            key: 'expired',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.expired,
            expiresAt: now.subtract(const Duration(days: 1)),
          ),
          makeRecord(
            key: 'active_sub',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.active,
            expiresAt: now.add(const Duration(days: 10)),
          ),
          makeRecord(
            key: 'lifetime',
            productId: 'pro_lifetime',
            type: ProductType.nonConsumable,
            state: PurchaseState.active,
          ),
        ],
      );
      expect(snap.isActive('pro'), isTrue);
      expect(snap['pro']?.productId, 'pro_lifetime');
      expect(snap['pro']?.isLifetime, isTrue);
      expect(snap.balance('coins'), 42);

      // Within 60s expiry leeway stays active; past leeway expires defensively.
      final withinLeeway = engine.snapshot(
        userId: 'u1',
        balances: const {},
        now: now,
        purchases: [
          makeRecord(
            key: 'sub1',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.active,
            expiresAt: now.subtract(const Duration(seconds: 30)),
          ),
        ],
      );
      expect(withinLeeway.isActive('pro'), isTrue);

      final pastLeeway = engine.snapshot(
        userId: 'u1',
        balances: const {},
        now: now,
        purchases: [
          makeRecord(
            key: 'sub1',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.active,
            expiresAt: now.subtract(const Duration(seconds: 61)),
          ),
        ],
      );
      expect(pastLeeway.isActive('pro'), isFalse);
      expect(pastLeeway['pro']?.state, PurchaseState.expired);
    });

    test('grace period grants access; onHold/paused/revoked/superseded do not', () {
      final graceSnap = engine.snapshot(
        userId: 'u1',
        balances: const {},
        now: now,
        purchases: [
          makeRecord(
            key: 'g1',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.inGracePeriod,
            expiresAt: now.subtract(const Duration(hours: 1)),
            gracePeriodExpiresAt: now.add(const Duration(days: 2)),
          ),
        ],
      );
      expect(graceSnap.isActive('pro'), isTrue);
      expect(graceSnap['pro']?.state, PurchaseState.inGracePeriod);

      for (final inactive in [
        PurchaseState.onHold,
        PurchaseState.paused,
        PurchaseState.expired,
        PurchaseState.revoked,
      ]) {
        final s = engine.snapshot(
          userId: 'u1',
          balances: const {},
          now: now,
          purchases: [
            makeRecord(
              key: 'k_$inactive',
              productId: 'pro_monthly',
              type: ProductType.subscription,
              state: inactive,
              expiresAt: now.add(const Duration(days: 5)),
              revokedAt: inactive == PurchaseState.revoked ? now : null,
            ),
          ],
        );
        expect(s.isActive('pro'), isFalse, reason: '$inactive must not grant');
      }

      final superseded = engine.snapshot(
        userId: 'u1',
        balances: const {},
        now: now,
        purchases: [
          makeRecord(
            key: 'old',
            productId: 'pro_monthly',
            type: ProductType.subscription,
            state: PurchaseState.active,
            expiresAt: now.add(const Duration(days: 10)),
            supersededBy: 'new',
          ),
        ],
      );
      expect(superseded.isActive('pro'), isFalse);
    });
  });

  group('IapService & IapHttpHandler', () {
    late DateTime now;
    late InMemoryIapRepository repo;
    late _FakeAppStoreGateway apple;
    late _FakeGooglePlayGateway google;
    late IapService service;
    late IapHttpHandler handler;

    setUp(() {
      now = DateTime.utc(2026, 12, 10, 12, 0);
      repo = InMemoryIapRepository();
      apple = _FakeAppStoreGateway();
      google = _FakeGooglePlayGateway();
      service = IapService(
        catalog: catalog,
        repository: repo,
        appStore: apple,
        googlePlay: google,
        clock: () => now,
      );
      handler = IapHttpHandler(
        service,
        authenticate: (req) {
          final auth = req.header('authorization');
          if (auth == null || !auth.startsWith('Bearer ')) return null;
          return auth.substring(7);
        },
      );
    });

    test('verifies subscription, enforces account token & ownership policy', () async {
      apple.onVerify = (req, ctx) async => StoreVerification(
        PurchaseRecord(
          key: 'app_store:orig_1',
          store: IapStore.appStore,
          productId: 'pro_monthly',
          storeProductId: 'ios.pro.monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          autoRenewing: true,
          accountToken: AccountToken.forUser('user-1'),
          updatedAt: now,
        ),
      );

      final res = await service.verifyPurchase(
        'user-1',
        const VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'ios.pro.monthly',
          verificationData: 'jws-1',
        ),
      );
      expect(res.outcome, VerificationOutcome.verified);
      expect(res.finishTransaction, isTrue);
      expect(res.entitlements.isActive('pro'), isTrue);

      // Account mismatch rejected
      apple.onVerify = (req, ctx) async => StoreVerification(
        PurchaseRecord(
          key: 'app_store:orig_2',
          store: IapStore.appStore,
          productId: 'pro_monthly',
          storeProductId: 'ios.pro.monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          accountToken: AccountToken.forUser('other-user'),
          updatedAt: now,
        ),
      );
      final mismatch = await service.verifyPurchase(
        'user-1',
        const VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'ios.pro.monthly',
          verificationData: 'jws-2',
        ),
      );
      expect(mismatch.outcome, VerificationOutcome.rejected);
      expect(mismatch.errorCode, IapErrorCodes.accountMismatch);
      expect(mismatch.finishTransaction, isTrue);

      // Owned by another user (with OwnershipPolicy.reject)
      apple.onVerify = (req, ctx) async => StoreVerification(
        PurchaseRecord(
          key: 'app_store:orig_1',
          store: IapStore.appStore,
          productId: 'pro_monthly',
          storeProductId: 'ios.pro.monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          updatedAt: now,
        ),
      );
      final stolen = await service.verifyPurchase(
        'user-2',
        const VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'ios.pro.monthly',
          verificationData: 'jws-1',
        ),
      );
      expect(stolen.outcome, VerificationOutcome.ownedByAnotherUser);
      expect(stolen.finishTransaction, isTrue);

      // OwnershipPolicy.transferToLatest transfers non-consumable/sub
      final transferService = IapService(
        catalog: catalog,
        repository: repo,
        appStore: apple,
        clock: () => now,
        ownershipPolicy: OwnershipPolicy.transferToLatest,
      );
      final transferred = await transferService.verifyPurchase(
        'user-2',
        const VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'ios.pro.monthly',
          verificationData: 'jws-1',
        ),
      );
      expect(transferred.outcome, VerificationOutcome.verified);
      expect(transferred.entitlements.isActive('pro'), isTrue);
    });

    test('consumable ledger grants once, spends atomically, and claws back on refund', () async {
      var afterGrantCalled = 0;
      google.onVerify = (req, ctx) async => StoreVerification(
        PurchaseRecord(
          key: 'google_play:tok_coins',
          store: IapStore.googlePlay,
          productId: 'coins_100',
          storeProductId: 'play_coins_100',
          type: ProductType.consumable,
          state: PurchaseState.active,
          purchasedAt: now,
          quantity: 2,
          updatedAt: now,
        ),
        afterGrant: (granted) async {
          afterGrantCalled++;
          return granted.copyWith(consumed: true, acknowledged: true);
        },
      );

      final req = const VerifyPurchaseRequest(
        store: IapStore.googlePlay,
        storeProductId: 'play_coins_100',
        verificationData: 'tok_coins',
      );
      final r1 = await service.verifyPurchase('u1', req);
      final r2 = await service.verifyPurchase('u1', req);
      expect(r1.entitlements.balance('coins'), 200);
      expect(r2.entitlements.balance('coins'), 200); // idempotent
      expect(afterGrantCalled, 2); // second call also fine, record has consumed=true
      expect((await repo.findPurchase('google_play:tok_coins'))?.consumed, isTrue);

      // Spend with idempotency + insufficient balance check
      final afterSpend1 = await service.spendCredits(
        'u1',
        currency: 'coins',
        amount: 50,
        idempotencyKey: 'tx1',
      );
      final afterSpend2 = await service.spendCredits(
        'u1',
        currency: 'coins',
        amount: 50,
        idempotencyKey: 'tx1',
      );
      expect(afterSpend1.balance('coins'), 150);
      expect(afterSpend2.balance('coins'), 150);
      await expectLater(
        service.spendCredits(
          'u1',
          currency: 'coins',
          amount: 200,
          idempotencyKey: 'tx2',
        ),
        throwsA(isA<InsufficientCreditsException>()),
      );

      // Revocation via webhook claws back 200 (balance goes negative: -50)
      google.onNotification = (req, ctx) async => StoreNotification(
        eventId: 'msg-void-1',
        type: 'VOIDED',
        updates: [
          StoreVerification(
            PurchaseRecord(
              key: 'google_play:tok_coins',
              store: IapStore.googlePlay,
              productId: 'coins_100',
              storeProductId: 'play_coins_100',
              type: ProductType.consumable,
              state: PurchaseState.revoked,
              purchasedAt: now,
              revokedAt: now,
              quantity: 2,
              updatedAt: now,
            ),
          ),
        ],
      );
      final wh = await service.handleNotification(
        IapStore.googlePlay,
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.googlePlayWebhook,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      expect(wh.statusCode, 200);
      expect((await service.entitlements('u1')).balance('coins'), -50);
    });

    test('REFUND_REVERSED clears revocation and restores entitlement', () async {
      await repo.upsertPurchase(
        PurchaseRecord(
          key: 'app_store:orig_rev',
          userId: 'u1',
          store: IapStore.appStore,
          productId: 'pro_monthly',
          storeProductId: 'ios.pro.monthly',
          type: ProductType.subscription,
          state: PurchaseState.revoked,
          purchasedAt: now.subtract(const Duration(days: 2)),
          expiresAt: now.add(const Duration(days: 28)),
          revokedAt: now.subtract(const Duration(hours: 1)),
          revocationReason: '1',
          autoRenewing: true,
          updatedAt: now.subtract(const Duration(hours: 1)),
        ),
      );
      expect((await service.entitlements('u1')).isActive('pro'), isFalse);

      apple.onNotification = (req, ctx) async => StoreNotification(
        eventId: 'apple-rev-reversed',
        type: 'REFUND_REVERSED',
        updates: [
          StoreVerification(
            PurchaseRecord(
              key: 'app_store:orig_rev',
              store: IapStore.appStore,
              productId: 'pro_monthly',
              storeProductId: 'ios.pro.monthly',
              type: ProductType.subscription,
              state: PurchaseState.active,
              purchasedAt: now.subtract(const Duration(days: 2)),
              expiresAt: now.add(const Duration(days: 28)),
              autoRenewing: true,
              updatedAt: now,
            ),
          ),
        ],
      );
      await service.handleNotification(
        IapStore.appStore,
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      final snap = await service.entitlements('u1');
      expect(snap.isActive('pro'), isTrue);
      final stored = await repo.findPurchase('app_store:orig_rev');
      expect(stored?.revokedAt, isNull);
    });

    test('linkedKey supersedes old subscription and stale records reconcile', () async {
      await repo.upsertPurchase(
        PurchaseRecord(
          key: 'google_play:old_tok',
          userId: 'u1',
          store: IapStore.googlePlay,
          productId: 'pro_monthly',
          storeProductId: 'play_pro_monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now.subtract(const Duration(days: 10)),
          expiresAt: now.add(const Duration(days: 20)),
          autoRenewing: true,
          updatedAt: now.subtract(const Duration(days: 10)),
        ),
      );

      google.onVerify = (req, ctx) async => StoreVerification(
        PurchaseRecord(
          key: 'google_play:new_tok',
          store: IapStore.googlePlay,
          productId: 'pro_monthly',
          storeProductId: 'play_pro_monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          autoRenewing: true,
          linkedKey: 'google_play:old_tok',
          updatedAt: now,
        ),
      );
      await service.verifyPurchase(
        'u1',
        const VerifyPurchaseRequest(
          store: IapStore.googlePlay,
          storeProductId: 'play_pro_monthly',
          verificationData: 'new_tok',
        ),
      );
      final oldRec = await repo.findPurchase('google_play:old_tok');
      expect(oldRec?.supersededBy, 'google_play:new_tok');

      // Advance time past new_tok expiry and stale threshold -> reconciles!
      now = now.add(const Duration(days: 31));
      google.onRefresh = (record, cat) async => StoreVerification(
        record.copyWith(
          expiresAt: now.add(const Duration(days: 29)),
          updatedAt: now,
        ),
      );
      final snap = await service.entitlements('u1');
      expect(snap.isActive('pro'), isTrue);
    });

    test('IapHttpHandler routing, auth, webhook deduplication & status codes', () async {
      // Unauthenticated GET /entitlements -> 401
      final unauth = await handler.handle(
        IapHttpRequest(
          method: 'GET',
          path: IapApiPaths.entitlements,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      expect(unauth.statusCode, 401);

      // Authenticated GET /entitlements -> 200
      final authed = await handler.handle(
        IapHttpRequest(
          method: 'GET',
          path: IapApiPaths.entitlements,
          headers: const {'Authorization': 'Bearer u1'},
          body: Uint8List(0),
        ),
      );
      expect(authed.statusCode, 200);
      expect(
        EntitlementSnapshot.fromJson(
          jsonDecode(authed.body) as Map<String, Object?>,
        ).userId,
        'u1',
      );

      // Malformed JSON -> 400
      final bad = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.verify,
          headers: const {'Authorization': 'Bearer u1'},
          body: Uint8List.fromList(utf8.encode('{bad')),
        ),
      );
      expect(bad.statusCode, 400);

      // Retryable StoreException -> 503
      apple.onVerify = (req, ctx) async => throw const StoreException(
        IapErrorCodes.storeUnavailable,
        'Apple down',
        retryable: true,
      );
      final retry = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.verify,
          headers: const {'Authorization': 'Bearer u1'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                const VerifyPurchaseRequest(
                  store: IapStore.appStore,
                  storeProductId: 'ios.pro.monthly',
                  verificationData: 'x',
                ).toJson(),
              ),
            ),
          ),
        ),
      );
      expect(retry.statusCode, 503);

      // Webhook invalid signature -> 401
      apple.onNotification = (req, ctx) async => throw const StoreException(
        IapErrorCodes.invalidSignature,
        'bad sig',
      );
      final badHook = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      expect(badHook.statusCode, 401);

      // Webhook deduplication -> 200 ok then 200 duplicate
      apple.onNotification = (req, ctx) async => const StoreNotification(
        eventId: 'evt-1',
        type: 'TEST',
        isTest: true,
      );
      final hook1 = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      final hook2 = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List(0),
        ),
      );
      expect(hook1.statusCode, 200);
      expect(jsonDecode(hook1.body), {'result': 'ok: TEST'});
      expect(jsonDecode(hook2.body), {'result': 'duplicate'});

      // Unknown route -> 404
      final missing = await handler.handle(
        IapHttpRequest(
          method: 'GET',
          path: '/nope',
          headers: const {},
          body: Uint8List(0),
        ),
      );
      expect(missing.statusCode, 404);
    });
  });
}

class _FakeAppStoreGateway implements AppStoreGateway {
  @override
  IapStore get store => IapStore.appStore;

  Future<StoreVerification> Function(
    VerifyPurchaseRequest,
    VerificationContext,
  )? onVerify;
  Future<StoreVerification> Function(PurchaseRecord, ProductCatalog)? onRefresh;
  Future<StoreNotification> Function(IapHttpRequest, NotificationContext)?
      onNotification;

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) => onVerify!(request, context);

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) => onRefresh!(record, catalog);

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) => onNotification!(request, context);
}

class _FakeGooglePlayGateway implements GooglePlayGateway {
  @override
  IapStore get store => IapStore.googlePlay;

  Future<StoreVerification> Function(
    VerifyPurchaseRequest,
    VerificationContext,
  )? onVerify;
  Future<StoreVerification> Function(PurchaseRecord, ProductCatalog)? onRefresh;
  Future<StoreNotification> Function(IapHttpRequest, NotificationContext)?
      onNotification;

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) => onVerify!(request, context);

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) => onRefresh!(record, catalog);

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) => onNotification!(request, context);
}
