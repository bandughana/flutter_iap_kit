import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:iap_kit_flutter/iap_kit_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final testCatalog = ProductCatalog([
    const ProductDefinition(
      id: 'pro_monthly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.monthly',
      googlePlayProductId: 'play_pro_monthly',
      googlePlayBasePlanIds: {'monthly-base'},
      paystack: PaystackProductConfig.subscription(planCode: 'PLN_monthly'),
      title: 'Pro Monthly',
    ),
    const ProductDefinition(
      id: 'pro_yearly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.yearly',
      googlePlayProductId: 'play_pro_yearly',
      googlePlayBasePlanIds: {'yearly-base'},
      paystack: PaystackProductConfig.subscription(planCode: 'PLN_yearly'),
      title: 'Pro Yearly',
    ),
    const ProductDefinition(
      id: 'coins_100',
      type: ProductType.consumable,
      credits: CreditGrant(currency: 'coins', amount: 100),
      appStoreProductId: 'ios.coins.100',
      googlePlayProductId: 'play_coins_100',
      paystack: PaystackProductConfig.oneTime(amount: 50000, currency: 'NGN'),
      title: '100 Coins',
    ),
  ]);

  group('IapKit native StoreKit 2 & Google Play Billing flows', () {
    test(
      'verifies App Store subscription with AccountToken and finishes only after finishTransaction=true',
      () async {
        String? currentUser = 'user-apple-1';
        final billing = _FakeStoreBillingClient(store: IapStore.appStore)
          ..products = [
            const StoreProduct(
              storeProductId: 'ios.pro.monthly',
              title: 'Pro Monthly',
              description: 'Monthly access',
              price: r'$9.99',
              rawPrice: 9.99,
              currencyCode: 'USD',
            ),
          ];
        final backend = _FakeIapBackend();
        backend.onVerify = (req) async {
          expect(req.store, IapStore.appStore);
          expect(req.storeProductId, 'ios.pro.monthly');
          expect(req.verificationData, 'sk2-jws-token');
          expect(req.transactionId, '200001');
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('user-apple-1', IapStore.appStore),
          );
        };

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => currentUser,
          storeBillingClient: billing,
        );
        addTearDown(iap.dispose);

        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);

        await iap.initialize();
        expect(iap.activeStore, IapStore.appStore);
        expect(iap.usesNativeStore, isTrue);

        final products = await iap.loadProducts();
        expect(products.single.id, 'pro_monthly');
        expect(products.single.price, r'$9.99');

        await iap.buy(products.single);
        expect(
          billing.lastAccountToken,
          AccountToken.forUser('user-apple-1'),
        );
        expect(billing.completedPurchases, isEmpty);

        // OS emits purchased transaction update.
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: '200001',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'sk2-jws-token',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);

        await _pumpEventQueue();
        expect(iap.entitlements.value?.isActive('pro'), isTrue);
        expect(billing.completedPurchases, hasLength(1));
        expect(billing.completedPurchases.single.purchaseId, '200001');
        expect(events.whereType<IapPurchaseVerified>(), hasLength(1));

        // Restore purchases also carries deterministic AccountToken.
        await iap.restorePurchases();
        expect(
          billing.lastRestoreAccountToken,
          AccountToken.forUser('user-apple-1'),
        );
      },
    );

    test(
      'filters Android base plans, resolves subscriptionChange, and passes consumable productType',
      () async {
        final billing = _FakeStoreBillingClient(store: IapStore.googlePlay)
          ..products = [
            const StoreProduct(
              storeProductId: 'play_pro_yearly',
              title: 'Pro Yearly',
              description: 'Annual access',
              price: r'$99.99',
              rawPrice: 99.99,
              currencyCode: 'USD',
              offers: [
                IapSubscriptionOffer(
                  id: 'token-hidden-legacy',
                  basePlanId: 'legacy-base',
                  price: r'$79.99',
                  rawPrice: 79.99,
                  currencyCode: 'USD',
                ),
                IapSubscriptionOffer(
                  id: 'token-yearly-base',
                  basePlanId: 'yearly-base',
                  price: r'$99.99',
                  rawPrice: 99.99,
                  currencyCode: 'USD',
                ),
              ],
            ),
            const StoreProduct(
              storeProductId: 'play_coins_100',
              title: '100 Coins',
              description: 'In-app coins',
              price: r'$4.99',
              rawPrice: 4.99,
              currencyCode: 'USD',
            ),
          ];

        final backend = _FakeIapBackend();
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          productId: 'coins_100',
          entitlements: _coinSnapshot('user-play-1', 100),
        );

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'user-play-1',
          storeBillingClient: billing,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        final products = await iap.loadProducts();
        final yearly = products.firstWhere((p) => p.id == 'pro_yearly');
        expect(yearly.offers, hasLength(1));
        expect(yearly.offers.single.basePlanId, 'yearly-base');

        await iap.buy(
          yearly,
          subscriptionChange: const IapSubscriptionChange(
            oldProductId: 'pro_monthly',
            replacementMode: IapReplacementMode.chargeProratedPrice,
          ),
        );
        expect(billing.lastOfferId, 'token-yearly-base');
        expect(billing.lastChange?.oldProductId, 'play_pro_monthly');
        expect(
          billing.lastChange?.replacementMode,
          IapReplacementMode.chargeProratedPrice,
        );

        // Emit consumable purchase update from Play.
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.googlePlay,
            purchaseId: 'GPA.1234',
            storeProductId: 'play_coins_100',
            verificationData: 'play-purchase-token-1',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await _pumpEventQueue();
        expect(iap.entitlements.value?.balance('coins'), 100);
        expect(
          billing.completedProductTypes.single,
          ProductType.consumable,
        );
      },
    );

    test(
      'never completes store pending or server pending transactions',
      () async {
        final billing = _FakeStoreBillingClient(store: IapStore.appStore);
        final backend = _FakeIapBackend();
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: VerificationOutcome.pending,
          finishTransaction: false,
          productId: 'pro_monthly',
          entitlements: EntitlementSnapshot.empty('u1'),
          message: 'Awaiting family organizer approval',
        );

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        // Store-level pending (Ask to Buy / Play pending).
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-pending-os',
            storeProductId: 'ios.pro.monthly',
            verificationData: '',
            status: StorePurchaseStatus.pending,
            pendingCompletePurchase: false,
          ),
        ]);
        await _pumpEventQueue();
        expect(backend.verifyCalls, 0);
        expect(billing.completedPurchases, isEmpty);

        // Store reports purchased, server returns pending + finishTransaction: false.
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.googlePlay,
            purchaseId: 'tx-pending-srv',
            storeProductId: 'play_pro_monthly',
            verificationData: 'tok-pending',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await _pumpEventQueue();
        expect(backend.verifyCalls, 1);
        expect(billing.completedPurchases, isEmpty);
        expect(events.whereType<IapPurchasePending>(), hasLength(2));
      },
    );

    test(
      'retries transient 5xx/network errors and leaves transaction unfinished when retries exhaust',
      () async {
        final billing = _FakeStoreBillingClient(store: IapStore.appStore);
        final backend = _FakeIapBackend();

        // Fail twice with 503, succeed on third attempt.
        var attempts = 0;
        backend.onVerify = (req) async {
          attempts++;
          if (attempts < 3) {
            throw const IapApiError(
              IapErrorCodes.storeUnavailable,
              'Try again later',
              statusCode: 503,
            );
          }
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('u1', IapStore.appStore),
          );
        };

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
          verifyRetryDelays: const [
            Duration(milliseconds: 5),
            Duration(milliseconds: 5),
          ],
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-retry-ok',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-retry-ok',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(attempts, 3);
        expect(billing.completedPurchases, hasLength(1));
        expect(events.whereType<IapPurchaseVerified>(), hasLength(1));

        // Now test exhausted retries -> finishTransaction must NOT be called.
        backend.onVerify = (_) async =>
            throw TimeoutException('Server timed out');
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-retry-fail',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-retry-fail',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(billing.completedPurchases, hasLength(1));
        expect(events.whereType<IapPurchaseError>(), hasLength(1));
      },
    );

    test(
      'queues purchases arriving while signed out and verifies once signed in',
      () async {
        String? activeUser;
        final billing = _FakeStoreBillingClient(store: IapStore.appStore);
        final backend = _FakeIapBackend();
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          productId: 'pro_monthly',
          entitlements: _proSnapshot(activeUser!, IapStore.appStore),
        );
        backend.onEntitlements = () async =>
            _proSnapshot(activeUser!, IapStore.appStore);

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => activeUser,
          storeBillingClient: billing,
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        // Store replays an unfinished purchase before login completes.
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-logged-out',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-queued',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await _pumpEventQueue();
        expect(backend.verifyCalls, 0);
        expect(billing.completedPurchases, isEmpty);
        expect(events.whereType<IapPurchasePending>(), hasLength(1));

        // User signs in.
        activeUser = 'user-signed-in';
        await iap.onUserChanged(activeUser);
        await _pumpEventQueue();

        expect(backend.verifyCalls, 1);
        expect(billing.completedPurchases, hasLength(1));
        expect(iap.entitlements.value?.isActive('pro'), isTrue);
        expect(events.whereType<IapPurchaseVerified>(), hasLength(1));

        // Sign-out clears cached entitlements.
        activeUser = null;
        await iap.onUserChanged(null);
        expect(iap.entitlements.value, isNull);
      },
    );

    test('deduplicates duplicate concurrent transaction updates', () async {
      final billing = _FakeStoreBillingClient(store: IapStore.appStore);
      final backend = _FakeIapBackend();
      final gate = Completer<VerifyPurchaseResponse>();
      backend.onVerify = (_) => gate.future;

      final iap = IapKit(
        catalog: testCatalog,
        backend: backend,
        userIdProvider: () => 'u1',
        storeBillingClient: billing,
      );
      addTearDown(iap.dispose);
      await iap.initialize();

      const update = StorePurchaseUpdate(
        store: IapStore.appStore,
        purchaseId: 'tx-dup-1',
        storeProductId: 'ios.pro.monthly',
        verificationData: 'jws-dup',
        status: StorePurchaseStatus.purchased,
        pendingCompletePurchase: true,
      );

      billing.emit([update, update]);
      await _pumpEventQueue();
      expect(backend.verifyCalls, 1);

      gate.complete(
        VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          productId: 'pro_monthly',
          entitlements: _proSnapshot('u1', IapStore.appStore),
        ),
      );
      await _pumpEventQueue();
      expect(billing.completedPurchases, hasLength(1));
    });

    test(
      'handles ownedByAnotherUser, rejected, and store canceled updates with correct completion',
      () async {
        final billing = _FakeStoreBillingClient(store: IapStore.appStore);
        final backend = _FakeIapBackend();
        var nextOutcome = VerificationOutcome.ownedByAnotherUser;
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: nextOutcome,
          finishTransaction: true,
          productId: 'pro_monthly',
          errorCode: nextOutcome == VerificationOutcome.ownedByAnotherUser
              ? IapErrorCodes.ownedByAnotherUser
              : IapErrorCodes.refunded,
          message: 'Handled on server',
          entitlements: EntitlementSnapshot.empty('u1'),
        );

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-owned-elsewhere',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-1',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await _pumpEventQueue();
        expect(events.last, isA<IapPurchaseOwnedByAnotherUser>());
        expect(billing.completedPurchases, hasLength(1));

        nextOutcome = VerificationOutcome.rejected;
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-rejected',
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-2',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await _pumpEventQueue();
        expect(events.last, isA<IapPurchaseRejected>());
        expect(billing.completedPurchases, hasLength(2));

        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.appStore,
            purchaseId: 'tx-canceled',
            storeProductId: 'ios.pro.monthly',
            verificationData: '',
            status: StorePurchaseStatus.canceled,
            pendingCompletePurchase: false,
          ),
        ]);
        await _pumpEventQueue();
        expect(events.last, isA<IapPurchaseCanceled>());
        expect(billing.completedPurchases, hasLength(2));
      },
    );
  });

  group('PaystackPaymentProvider & Web/Desktop flows', () {
    test(
      'externalBrowser launches browser, wakes early on AppLifecycleState.resumed, verifies, and supports manage/cancel',
      () async {
        final billing = _FakeStoreBillingClient(store: null);
        final backend = _FakeIapBackend();
        backend.onPaystackProducts = () async => const PaystackProductsResponse([
          PaystackProductInfo(
            productId: 'pro_monthly',
            amount: 500000,
            currency: 'NGN',
            interval: 'monthly',
            name: 'Pro Monthly Plan',
          ),
        ]);
        backend.onCreateCheckout = (req) async =>
            const PaystackCheckoutResponse(
              authorizationUrl: 'https://checkout.paystack.com/ext-1',
              accessCode: 'acc-ext-1',
              reference: 'ref-ext-1',
            );

        var verifyCount = 0;
        backend.onVerify = (req) async {
          verifyCount++;
          expect(req.store, IapStore.paystack);
          expect(req.verificationData, 'ref-ext-1');
          if (verifyCount == 1) {
            return VerifyPurchaseResponse(
              outcome: VerificationOutcome.pending,
              finishTransaction: false,
              productId: 'pro_monthly',
              entitlements: EntitlementSnapshot.empty('u-desk'),
            );
          }
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('u-desk', IapStore.paystack),
          );
        };

        final launched = <({Uri url, LaunchMode mode, String? windowName})>[];
        final paystack = PaystackPaymentProvider(
          backend: backend,
          checkoutMode: PaystackCheckoutMode.externalBrowser,
          defaultEmailProvider: () => 'desk@example.com',
          pollIntervals: const [
            Duration(seconds: 30),
            Duration(seconds: 30),
            Duration(seconds: 30),
          ],
          urlLauncher: (
            url, {
            LaunchMode mode = LaunchMode.platformDefault,
            String? webOnlyWindowName,
          }) async {
            launched.add((url: url, mode: mode, windowName: webOnlyWindowName));
            return true;
          },
        );

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'u-desk',
          storeBillingClient: billing,
          paymentProviders: [paystack],
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        expect(iap.activeStore, IapStore.paystack);
        expect(iap.usesNativeStore, isFalse);

        final products = await iap.loadProducts();
        final monthly = products.firstWhere((p) => p.id == 'pro_monthly');
        expect(monthly.price, 'NGN 5000.00');
        expect(monthly.title, 'Pro Monthly Plan');

        final buyFuture = iap.buy(monthly);
        await _pumpEventQueue();
        expect(launched.single.mode, LaunchMode.externalApplication);
        expect(events.whereType<IapCheckoutLaunched>(), hasLength(1));

        // First resume -> verify returns pending; second resume -> verified!
        iap.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await _pumpEventQueue();
        expect(verifyCount, 1);

        iap.didChangeAppLifecycleState(AppLifecycleState.resumed);
        final result = await buyFuture;
        await _pumpEventQueue();
        expect(result?.outcome, VerificationOutcome.verified);
        expect(iap.entitlements.value?.isActive('pro'), isTrue);
        expect(events.whereType<IapPurchaseVerified>(), hasLength(1));

        // Manage & cancel Paystack subscription.
        backend.onManage = (req) async => PaystackManageResponse(
          manageUrl: req.cancel ? null : 'https://paystack.com/manage/sub-1',
          entitlements: _proSnapshot(
            'u-desk',
            IapStore.paystack,
            willRenew: !req.cancel,
          ),
        );
        expect(await iap.manageSubscriptions(), isTrue);
        expect(launched.last.url.toString(), 'https://paystack.com/manage/sub-1');

        final cancelled = await iap.cancelPaystackSubscription('pro_monthly');
        expect(cancelled['pro']?.willRenew, isFalse);
      },
    );

    test(
      'sameTab launches with _self, returns null, and completes when handleLaunchUri runs',
      () async {
        final billing = _FakeStoreBillingClient(store: null);
        final backend = _FakeIapBackend();
        backend.onCreateCheckout = (req) async =>
            const PaystackCheckoutResponse(
              authorizationUrl: 'https://checkout.paystack.com/web-1',
              accessCode: 'acc-web-1',
              reference: 'ref-web-1',
            );
        backend.onVerify = (req) async {
          expect(req.store, IapStore.paystack);
          expect(req.verificationData, 'ref-web-1');
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('u-web', IapStore.paystack),
          );
        };

        final launched = <({Uri url, LaunchMode mode, String? windowName})>[];
        final paystack = PaystackPaymentProvider(
          backend: backend,
          checkoutMode: PaystackCheckoutMode.sameTab,
          defaultEmailProvider: () => 'web@example.com',
          callbackUrl: 'https://app.example.com/billing',
          urlLauncher: (
            url, {
            LaunchMode mode = LaunchMode.platformDefault,
            String? webOnlyWindowName,
          }) async {
            launched.add((url: url, mode: mode, windowName: webOnlyWindowName));
            return true;
          },
        );

        final iap = IapKit(
          catalog: testCatalog,
          backend: backend,
          userIdProvider: () => 'u-web',
          storeBillingClient: billing,
          paymentProviders: [paystack],
        );
        addTearDown(iap.dispose);
        final events = <IapPurchaseEvent>[];
        final sub = iap.events.listen(events.add);
        addTearDown(sub.cancel);
        await iap.initialize();

        final products = await iap.loadProducts();
        final res = await iap.buy(products.first);
        await _pumpEventQueue();
        expect(res, isNull);
        expect(launched.single.windowName, '_self');
        expect(events.single, isA<IapCheckoutLaunched>());

        // User returns to Flutter Web app with Paystack reference in URL.
        final verified = await iap.handleLaunchUri(
          Uri.parse('https://app.example.com/billing?trxref=ref-web-1&reference=ref-web-1'),
        );
        await _pumpEventQueue();
        expect(verified?.outcome, VerificationOutcome.verified);
        expect(iap.entitlements.value?.isActive('pro'), isTrue);
        expect(events.last, isA<IapPurchaseVerified>());
      },
    );
  });

  group('HttpIapBackend', () {
    test('joins paths cleanly, attaches bearer tokens, and parses JSON & IapApiError', () async {
      final seen = <({String method, String path, String? auth, String body})>[];
      final mockClient = MockClient((http.Request req) async {
        seen.add((
          method: req.method,
          path: req.url.path,
          auth: req.headers['Authorization'],
          body: req.body,
        ));

        if (req.url.path == '/iap/entitlements') {
          return http.Response(
            jsonEncode(_proSnapshot('u-http', IapStore.appStore).toJson()),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/iap/verify') {
          return http.Response(
            jsonEncode(
              const IapApiError(
                IapErrorCodes.ownedByAnotherUser,
                'Already linked',
                statusCode: 409,
              ).toJson(),
            ),
            409,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/iap/paystack/products') {
          return http.Response(
            jsonEncode(
              const PaystackProductsResponse([
                PaystackProductInfo(
                  productId: 'pro_monthly',
                  amount: 1000,
                  currency: 'USD',
                ),
              ]).toJson(),
            ),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final backend = HttpIapBackend(
        baseUri: Uri.parse('https://api.example.com/iap/'),
        authTokenProvider: () async => 'jwt-secret-1',
        httpClient: mockClient,
      );
      addTearDown(backend.close);

      final snap = await backend.fetchEntitlements();
      expect(snap.isActive('pro'), isTrue);
      expect(seen.last.path, '/iap/entitlements');
      expect(seen.last.auth, 'Bearer jwt-secret-1');

      final catalog = await backend.fetchPaystackProducts();
      expect(catalog.products.single.amount, 1000);
      expect(seen.last.auth, isNull);

      await expectLater(
        backend.verifyPurchase(
          const VerifyPurchaseRequest(
            store: IapStore.appStore,
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws',
          ),
        ),
        throwsA(
          isA<IapApiError>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.code, 'code', IapErrorCodes.ownedByAnotherUser),
        ),
      );
      expect(seen.last.path, '/iap/verify');
      expect(seen.last.auth, 'Bearer jwt-secret-1');
    });
  });
}

EntitlementSnapshot _proSnapshot(
  String userId,
  IapStore store, {
  bool willRenew = true,
}) => EntitlementSnapshot(
  userId: userId,
  entitlements: [
    Entitlement(
      id: 'pro',
      isActive: true,
      state: PurchaseState.active,
      productId: 'pro_monthly',
      store: store,
      expiresAt: DateTime.utc(2027, 1, 10),
      willRenew: willRenew,
    ),
  ],
  balances: const {},
  generatedAt: DateTime.utc(2026, 12, 10),
);

EntitlementSnapshot _coinSnapshot(String userId, int coins) =>
    EntitlementSnapshot(
      userId: userId,
      entitlements: const [],
      balances: {'coins': coins},
      generatedAt: DateTime.utc(2026, 12, 10),
    );

Future<void> _pumpEventQueue() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

class _FakeStoreBillingClient implements StoreBillingClient {
  _FakeStoreBillingClient({required this.store});

  @override
  final IapStore? store;

  final StreamController<List<StorePurchaseUpdate>> _controller =
      StreamController<List<StorePurchaseUpdate>>.broadcast();

  List<StoreProduct> products = const [];
  bool available = true;
  String? lastAccountToken;
  String? lastRestoreAccountToken;
  String? lastOfferId;
  IapSubscriptionChange? lastChange;
  final List<StorePurchaseUpdate> completedPurchases = [];
  final List<ProductType> completedProductTypes = [];

  void emit(List<StorePurchaseUpdate> updates) {
    _controller.add(updates);
  }

  @override
  Stream<List<StorePurchaseUpdate>> get purchaseStream => _controller.stream;

  @override
  Future<bool> isAvailable() async => store != null && available;

  @override
  Future<List<StoreProduct>> queryProducts(Set<String> storeProductIds) async => [
        for (final p in products)
          if (storeProductIds.contains(p.storeProductId)) p,
      ];

  @override
  Future<bool> buy({
    required StoreProduct product,
    required ProductType productType,
    required String accountToken,
    String? offerId,
    IapSubscriptionChange? subscriptionChange,
  }) async {
    lastAccountToken = accountToken;
    lastOfferId = offerId;
    lastChange = subscriptionChange;
    return true;
  }

  @override
  Future<void> completePurchase(
    StorePurchaseUpdate purchase, {
    required ProductType productType,
  }) async {
    completedPurchases.add(purchase);
    completedProductTypes.add(productType);
  }

  @override
  Future<void> restorePurchases({required String accountToken}) async {
    lastRestoreAccountToken = accountToken;
  }

  @override
  Future<bool> openManageSubscriptions({
    String? storeProductId,
    String? androidPackageName,
  }) async => true;

  @override
  void dispose() {
    unawaited(_controller.close());
  }
}

class _FakeIapBackend implements IapBackend {
  int verifyCalls = 0;

  Future<VerifyPurchaseResponse> Function(VerifyPurchaseRequest req)? onVerify;
  Future<EntitlementSnapshot> Function()? onEntitlements;
  Future<PaystackProductsResponse> Function()? onPaystackProducts;
  Future<PaystackCheckoutResponse> Function(PaystackCheckoutRequest req)?
  onCreateCheckout;
  Future<PaystackManageResponse> Function(PaystackManageRequest req)? onManage;

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(VerifyPurchaseRequest request) {
    verifyCalls++;
    return onVerify!.call(request);
  }

  @override
  Future<EntitlementSnapshot> fetchEntitlements() =>
      onEntitlements != null
      ? onEntitlements!()
      : Future.value(EntitlementSnapshot.empty('u1'));

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() =>
      onPaystackProducts != null
      ? onPaystackProducts!()
      : Future.value(const PaystackProductsResponse([]));

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) => onCreateCheckout!(request);

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) => onManage!(request);
}
