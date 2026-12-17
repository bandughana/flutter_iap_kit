import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:test/test.dart';

void main() {
  group('IapStore & ProductType & PurchaseState', () {
    test('wire round-trips', () {
      for (final store in IapStore.values) {
        expect(IapStore.fromWire(store.wireName), store);
      }
      expect(IapStore.appStore.isPlatformStore, isTrue);
      expect(IapStore.googlePlay.isPlatformStore, isTrue);
      expect(IapStore.paystack.isPlatformStore, isFalse);
      expect(() => IapStore.fromWire('stripe'), throwsFormatException);

      for (final type in ProductType.values) {
        expect(ProductType.fromWire(type.wireName), type);
      }
      expect(() => ProductType.fromWire('unknown'), throwsFormatException);

      for (final state in PurchaseState.values) {
        expect(PurchaseState.fromWire(state.wireName), state);
      }
      expect(() => PurchaseState.fromWire('unknown'), throwsFormatException);
    });

    test('PurchaseState.grantsAccess follows store lifecycle', () {
      expect(PurchaseState.active.grantsAccess, isTrue);
      expect(PurchaseState.inGracePeriod.grantsAccess, isTrue);
      expect(PurchaseState.pending.grantsAccess, isFalse);
      expect(PurchaseState.onHold.grantsAccess, isFalse);
      expect(PurchaseState.paused.grantsAccess, isFalse);
      expect(PurchaseState.expired.grantsAccess, isFalse);
      expect(PurchaseState.revoked.grantsAccess, isFalse);
    });
  });

  group('ProductCatalog', () {
    test('JSON round-trip and lookups', () {
      final catalog = ProductCatalog([
        const ProductDefinition(
          id: 'pro_monthly',
          type: ProductType.subscription,
          entitlements: {'pro'},
          appStoreProductId: 'com.app.pro.monthly',
          googlePlayProductId: 'pro_sub',
          googlePlayBasePlanIds: {'monthly'},
          paystack: PaystackProductConfig.subscription(planCode: 'PLN_monthly'),
          title: 'Pro Monthly',
        ),
        const ProductDefinition(
          id: 'coins_100',
          type: ProductType.consumable,
          credits: CreditGrant(currency: 'coins', amount: 100),
          appStoreProductId: 'com.app.coins.100',
          googlePlayProductId: 'coins_100',
          paystack: PaystackProductConfig.oneTime(amount: 50000, currency: 'NGN'),
        ),
      ]);

      final decoded = ProductCatalog.fromJson(catalog.toJson());
      expect(decoded.products, hasLength(2));
      expect(decoded.byId('pro_monthly')?.googlePlayBasePlanIds, {'monthly'});
      expect(
        decoded.byStoreProductId(IapStore.appStore, 'com.app.coins.100')?.id,
        'coins_100',
      );
      expect(
        decoded.byStoreProductId(IapStore.paystack, 'pro_monthly')?.id,
        'pro_monthly',
      );
      expect(decoded.byPaystackPlanCode('PLN_monthly')?.id, 'pro_monthly');
      expect(decoded.forStore(IapStore.googlePlay), hasLength(2));
    });

    test('PaystackProductConfig round-trips subaccount and split fields', () {
      const subCfg = PaystackProductConfig.subscription(
        planCode: 'PLN_monthly',
        subaccount: 'ACCT_sub123',
        transactionCharge: 500,
        bearer: 'subaccount',
      );
      final subDecoded = PaystackProductConfig.fromJson(subCfg.toJson());
      expect(subDecoded.planCode, 'PLN_monthly');
      expect(subDecoded.subaccount, 'ACCT_sub123');
      expect(subDecoded.splitCode, isNull);
      expect(subDecoded.transactionCharge, 500);
      expect(subDecoded.bearer, 'subaccount');

      const splitCfg = PaystackProductConfig.oneTime(
        amount: 50000,
        currency: 'GHS',
        splitCode: 'SPL_split123',
      );
      final splitDecoded = PaystackProductConfig.fromJson(splitCfg.toJson());
      expect(splitDecoded.amount, 50000);
      expect(splitDecoded.currency, 'GHS');
      expect(splitDecoded.subaccount, isNull);
      expect(splitDecoded.splitCode, 'SPL_split123');
    });

    test('rejects duplicate catalog or store product ids', () {
      expect(
        () => ProductCatalog([
          const ProductDefinition(id: 'a', type: ProductType.nonConsumable),
          const ProductDefinition(id: 'a', type: ProductType.nonConsumable),
        ]),
        throwsArgumentError,
      );
      expect(
        () => ProductCatalog([
          const ProductDefinition(
            id: 'a',
            type: ProductType.nonConsumable,
            appStoreProductId: 'same',
          ),
          const ProductDefinition(
            id: 'b',
            type: ProductType.nonConsumable,
            appStoreProductId: 'same',
          ),
        ]),
        throwsArgumentError,
      );
    });
  });

  group('AccountToken', () {
    test('produces deterministic UUIDv5 scoped by namespace', () {
      final t1 = AccountToken.forUser('user-123');
      final t2 = AccountToken.forUser('user-123');
      final tOtherUser = AccountToken.forUser('user-456');
      final tOtherNs = AccountToken.forUser(
        'user-123',
        namespace: '11111111-2222-4333-8444-555555555555',
      );

      expect(t1, t2);
      expect(t1, isNot(tOtherUser));
      expect(t1, isNot(tOtherNs));
      // UUID v5 format check: version nibble 5, variant nibble 8/9/a/b
      expect(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(t1),
        isTrue,
      );
      expect(AccountToken.matches(t1, t1.toUpperCase()), isTrue);
      expect(AccountToken.matches(t1, null), isFalse);
    });
  });

  group('Wire DTOs', () {
    test('EntitlementSnapshot round-trips', () {
      final now = DateTime.utc(2026, 12, 1, 12, 0);
      final snap = EntitlementSnapshot(
        userId: 'u1',
        entitlements: [
          Entitlement(
            id: 'pro',
            isActive: true,
            state: PurchaseState.inGracePeriod,
            productId: 'pro_monthly',
            store: IapStore.appStore,
            expiresAt: now.add(const Duration(days: 30)),
            gracePeriodExpiresAt: now.add(const Duration(days: 3)),
            willRenew: true,
            isSandbox: true,
            purchasedAt: now,
          ),
        ],
        balances: const {'coins': 250},
        generatedAt: now,
      );

      final roundTripped = EntitlementSnapshot.fromJson(snap.toJson());
      expect(roundTripped.userId, 'u1');
      expect(roundTripped.isActive('pro'), isTrue);
      expect(roundTripped['pro']?.state, PurchaseState.inGracePeriod);
      expect(roundTripped.activeEntitlementIds, {'pro'});
      expect(roundTripped.balance('coins'), 250);
      expect(roundTripped.balance('gems'), 0);
    });

    test('VerifyPurchaseRequest/Response and Paystack DTOs round-trip', () {
      final verifyReq = VerifyPurchaseRequest.fromJson(
        const VerifyPurchaseRequest(
          store: IapStore.googlePlay,
          storeProductId: 'pro_sub',
          verificationData: 'tok-1',
          transactionId: 'GPA.123',
          isRestore: true,
        ).toJson(),
      );
      expect(verifyReq.store, IapStore.googlePlay);
      expect(verifyReq.isRestore, isTrue);

      final verifyRes = VerifyPurchaseResponse.fromJson(
        VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          entitlements: EntitlementSnapshot.empty('u1'),
          productId: 'pro_monthly',
        ).toJson(),
      );
      expect(verifyRes.outcome, VerificationOutcome.verified);
      expect(verifyRes.finishTransaction, isTrue);

      final checkoutReq = PaystackCheckoutRequest.fromJson(
        const PaystackCheckoutRequest(
          productId: 'coins_100',
          email: 'a@b.com',
          callbackUrl: 'https://app.example/cb',
          quantity: 2,
        ).toJson(),
      );
      expect(checkoutReq.quantity, 2);

      final checkoutRes = PaystackCheckoutResponse.fromJson(
        const PaystackCheckoutResponse(
          authorizationUrl: 'https://checkout.paystack.com/xyz',
          accessCode: 'ac_1',
          reference: 'ref_1',
        ).toJson(),
      );
      expect(checkoutRes.reference, 'ref_1');

      final productsRes = PaystackProductsResponse.fromJson(
        const PaystackProductsResponse([
          PaystackProductInfo(
            productId: 'pro_monthly',
            amount: 100000,
            currency: 'NGN',
            interval: 'monthly',
            name: 'Pro',
          ),
        ]).toJson(),
      );
      expect(productsRes.products.single.interval, 'monthly');

      final manageReq = PaystackManageRequest.fromJson(
        const PaystackManageRequest(productId: 'pro_monthly', cancel: true)
            .toJson(),
      );
      expect(manageReq.cancel, isTrue);

      final manageRes = PaystackManageResponse.fromJson(
        PaystackManageResponse(
          manageUrl: 'https://paystack.com/manage/abc',
          entitlements: EntitlementSnapshot.empty('u1'),
        ).toJson(),
      );
      expect(manageRes.manageUrl, isNotNull);

      final err = IapApiError.fromJson(
        const IapApiError(
          IapErrorCodes.unknownProduct,
          'Missing',
          statusCode: 400,
        ).toJson(),
        400,
      );
      expect(err.code, IapErrorCodes.unknownProduct);
      expect(err.statusCode, 400);
    });
  });
}
