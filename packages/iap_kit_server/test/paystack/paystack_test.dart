import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:test/test.dart';

void main() {
  const secret = 'sk_test_super_secret_123';
  late DateTime now;
  late ProductCatalog catalog;

  setUp(() {
    now = DateTime.utc(2026, 12, 10, 12, 0);
    catalog = ProductCatalog([
      const ProductDefinition(
        id: 'pro_monthly',
        type: ProductType.subscription,
        entitlements: {'pro'},
        paystack: PaystackProductConfig.subscription(planCode: 'PLN_monthly'),
        title: 'Pro Monthly',
      ),
      const ProductDefinition(
        id: 'coins_100',
        type: ProductType.consumable,
        credits: CreditGrant(currency: 'coins', amount: 100),
        paystack: PaystackProductConfig.oneTime(amount: 50000, currency: 'NGN'),
        title: '100 Coins',
      ),
    ]);
  });

  String signWebhook(Uint8List rawBody, {String key = secret}) =>
      Hmac(sha512, utf8.encode(key))
          .convert(rawBody)
          .bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();

  group('PaystackModule', () {
    test('initializes one-time & plan checkouts with metadata & caches plans', () async {
      var planHits = 0;
      Map<String, Object?>? lastInitBody;
      final client = MockClient((req) async {
        if (req.method == 'GET' && req.url.path == '/plan/PLN_monthly') {
          planHits++;
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 42,
                'plan_code': 'PLN_monthly',
                'name': 'Pro Monthly',
                'amount': 250000,
                'currency': 'NGN',
                'interval': 'monthly',
              },
            }),
            200,
          );
        }
        if (req.method == 'POST' && req.url.path == '/transaction/initialize') {
          lastInitBody =
              (jsonDecode(req.body) as Map).cast<String, Object?>();
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'authorization_url': 'https://checkout.paystack.com/auth_1',
                'access_code': 'ac_1',
                'reference': lastInitBody!['reference'],
              },
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final module = PaystackModule(
        secretKey: secret,
        channels: const ['card', 'bank'],
        httpClient: client,
        clock: () => now,
      );

      final products = await module.listProducts(catalog);
      expect(products, hasLength(2));
      expect(products.first.amount, 250000);
      expect(products.first.interval, 'monthly');

      final subSession = CheckoutSession(
        reference: 'iapk_sub_1',
        userId: 'u1',
        productId: 'pro_monthly',
        quantity: 1,
        email: 'u1@example.com',
        createdAt: now,
        planCode: 'PLN_monthly',
      );
      final checkout = await module.initializeCheckout(
        subSession,
        catalog.byId('pro_monthly')!,
        callbackUrl: 'https://app.example.com/return',
      );
      expect(checkout.authorizationUrl, 'https://checkout.paystack.com/auth_1');
      expect(lastInitBody?['plan'], 'PLN_monthly');
      expect(lastInitBody?['amount'], '250000');
      expect(lastInitBody?['channels'], ['card', 'bank']);
      expect(
        ((lastInitBody?['metadata'] as Map)['iap_kit'] as Map)['user_id'],
        'u1',
      );
      expect(planHits, 1); // cached plan reused
    });

    test('verifies success, pending, failed, amount/currency mismatch, and all sub statuses', () async {
      final repo = InMemoryIapRepository();
      await repo.saveCheckoutSession(
        CheckoutSession(
          reference: 'ref_coins',
          userId: 'u1',
          productId: 'coins_100',
          quantity: 2,
          email: 'u1@example.com',
          createdAt: now,
          amount: 100000,
          currency: 'NGN',
        ),
      );

      VerificationContext ctx(String userId) => VerificationContext(
        userId: userId,
        expectedAccountToken: AccountToken.forUser(userId),
        catalog: catalog,
        repository: repo,
        now: now,
      );

      // Unknown reference -> invalidPurchase
      final module0 = PaystackModule(
        secretKey: secret,
        httpClient: MockClient((_) async => http.Response('', 500)),
        clock: () => now,
      );
      await expectLater(
        module0.verify(
          const VerifyPurchaseRequest(
            store: IapStore.paystack,
            storeProductId: 'coins_100',
            verificationData: 'unknown_ref',
          ),
          ctx('u1'),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidPurchase,
          ),
        ),
      );

      // Pending transaction
      final pendingModule = PaystackModule(
        secretKey: secret,
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 1,
                'reference': 'ref_coins',
                'status': 'ongoing',
                'domain': 'test',
              },
            }),
            200,
          ),
        ),
        clock: () => now,
      );
      final pendingRes = await pendingModule.verify(
        const VerifyPurchaseRequest(
          store: IapStore.paystack,
          storeProductId: 'coins_100',
          verificationData: 'ref_coins',
        ),
        ctx('u1'),
      );
      expect(pendingRes.record.state, PurchaseState.pending);
      expect(pendingRes.record.isSandbox, isTrue);

      // Underpaid rejected
      final underpaidModule = PaystackModule(
        secretKey: secret,
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 1,
                'reference': 'ref_coins',
                'status': 'success',
                'amount': 50000, // expected 100000 for quantity=2
                'currency': 'NGN',
              },
            }),
            200,
          ),
        ),
        clock: () => now,
      );
      await expectLater(
        underpaidModule.verify(
          const VerifyPurchaseRequest(
            store: IapStore.paystack,
            storeProductId: 'coins_100',
            verificationData: 'ref_coins',
          ),
          ctx('u1'),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidPurchase,
          ),
        ),
      );

      // Currency mismatch rejected
      final badCurrModule = PaystackModule(
        secretKey: secret,
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 1,
                'reference': 'ref_coins',
                'status': 'success',
                'amount': 100000,
                'currency': 'USD',
              },
            }),
            200,
          ),
        ),
        clock: () => now,
      );
      await expectLater(
        badCurrModule.verify(
          const VerifyPurchaseRequest(
            store: IapStore.paystack,
            storeProductId: 'coins_100',
            verificationData: 'ref_coins',
          ),
          ctx('u1'),
        ),
        throwsA(isA<StoreException>()),
      );

      // Subscription statuses: active, non-renewing, attention (grace vs onHold), cancelled, completed
      await repo.saveCheckoutSession(
        CheckoutSession(
          reference: 'ref_sub',
          userId: 'u1',
          productId: 'pro_monthly',
          quantity: 1,
          email: 'u1@example.com',
          createdAt: now,
          planCode: 'PLN_monthly',
        ),
      );
      final futureNext = now.add(const Duration(days: 20)).toIso8601String();
      final recentFail = now.subtract(const Duration(days: 1)).toIso8601String();
      final oldFail = now.subtract(const Duration(days: 5)).toIso8601String();

      final subCases = [
        ('active', futureNext, PurchaseState.active, true),
        ('non-renewing', futureNext, PurchaseState.active, false),
        ('attention', recentFail, PurchaseState.inGracePeriod, true),
        ('attention', oldFail, PurchaseState.onHold, true),
        ('cancelled', futureNext, PurchaseState.active, false),
        ('completed', futureNext, PurchaseState.expired, false),
      ];

      for (final (st, nextDate, expectedState, expectedRenew) in subCases) {
        final subMod = PaystackModule(
          secretKey: secret,
          failedPaymentGracePeriod: const Duration(days: 3),
          httpClient: MockClient((req) async {
            if (req.url.path == '/plan/PLN_monthly') {
              return http.Response(
                jsonEncode({
                  'status': true,
                  'data': {
                    'id': 42,
                    'plan_code': 'PLN_monthly',
                    'amount': 250000,
                    'currency': 'NGN',
                    'interval': 'monthly',
                  },
                }),
                200,
              );
            }
            if (req.url.path == '/transaction/verify/ref_sub') {
              return http.Response(
                jsonEncode({
                  'status': true,
                  'data': {
                    'id': 77,
                    'reference': 'ref_sub',
                    'status': 'success',
                    'domain': 'test',
                    'paid_at': now.toIso8601String(),
                    'plan': 'PLN_monthly',
                    'customer': {'id': 9, 'customer_code': 'CUS_9'},
                  },
                }),
                200,
              );
            }
            if (req.url.path == '/subscription') {
              return http.Response(
                jsonEncode({
                  'status': true,
                  'data': [
                    {
                      'subscription_code': 'SUB_99',
                      'email_token': 'tok_email_99',
                      'status': st,
                      'next_payment_date': nextDate,
                      'plan': {'plan_code': 'PLN_monthly'},
                      'customer': {'customer_code': 'CUS_9'},
                    },
                  ],
                }),
                200,
              );
            }
            return http.Response('', 404);
          }),
          clock: () => now,
        );
        final subRes = await subMod.verify(
          const VerifyPurchaseRequest(
            store: IapStore.paystack,
            storeProductId: 'pro_monthly',
            verificationData: 'ref_sub',
          ),
          ctx('u1'),
        );
        expect(subRes.record.state, expectedState, reason: 'status=$st');
        expect(subRes.record.autoRenewing, expectedRenew, reason: 'status=$st');
        expect(subRes.record.aliases, containsAll([
          'paystack:sub:SUB_99',
          'paystack:customer_plan:CUS_9:PLN_monthly',
        ]));
      }
    });

    test('end-to-end IapService + IapHttpHandler + PaystackModule flow', () async {
      final repo = InMemoryIapRepository();
      var subscriptionStatus = 'active';
      var nextPayment = now.add(const Duration(days: 30));
      var txStatus = 'success';

      final paystackHttp = MockClient((req) async {
        final path = req.url.path;
        if (path == '/plan/PLN_monthly') {
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 42,
                'plan_code': 'PLN_monthly',
                'name': 'Pro Monthly',
                'amount': 250000,
                'currency': 'NGN',
                'interval': 'monthly',
              },
            }),
            200,
          );
        }
        if (path == '/transaction/initialize') {
          final b = (jsonDecode(req.body) as Map).cast<String, Object?>();
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'authorization_url': 'https://checkout.paystack.com/${b['reference']}',
                'access_code': 'ac_e2e',
                'reference': b['reference'],
              },
            }),
            200,
          );
        }
        if (path.startsWith('/transaction/verify/')) {
          final ref = path.split('/').last;
          final session = await repo.findCheckoutSession(ref);
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 501,
                'reference': ref,
                'status': txStatus,
                'domain': 'live',
                'paid_at': now.toIso8601String(),
                'plan': session?.planCode,
                'amount': session?.amount ?? 250000,
                'currency': 'NGN',
                'customer': {'id': 9, 'customer_code': 'CUS_e2e'},
                'metadata': {
                  'iap_kit': {
                    'user_id': session?.userId,
                    'product_id': session?.productId,
                    'quantity': session?.quantity,
                    'reference': ref,
                  },
                },
              },
            }),
            200,
          );
        }
        if (path == '/subscription') {
          return http.Response(
            jsonEncode({
              'status': true,
              'data': [
                {
                  'subscription_code': 'SUB_e2e',
                  'email_token': 'em_tok_e2e',
                  'status': subscriptionStatus,
                  'next_payment_date': nextPayment.toIso8601String(),
                  'plan': {'plan_code': 'PLN_monthly'},
                  'customer': {'customer_code': 'CUS_e2e'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/subscription/SUB_e2e') {
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'subscription_code': 'SUB_e2e',
                'email_token': 'em_tok_e2e',
                'status': subscriptionStatus,
                'next_payment_date': nextPayment.toIso8601String(),
                'plan': {'plan_code': 'PLN_monthly'},
                'customer': {'customer_code': 'CUS_e2e'},
              },
            }),
            200,
          );
        }
        if (path == '/subscription/SUB_e2e/manage/link') {
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {'link': 'https://paystack.com/manage/SUB_e2e'},
            }),
            200,
          );
        }
        if (path == '/subscription/disable') {
          subscriptionStatus = 'non-renewing';
          return http.Response(
            jsonEncode({'status': true, 'message': 'Subscription disabled'}),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final paystack = PaystackModule(
        secretKey: secret,
        httpClient: paystackHttp,
        clock: () => now,
      );
      final service = IapService(
        catalog: catalog,
        repository: repo,
        paystack: paystack,
        paystackCallbackUrls: const ['https://app.example.com/'],
        clock: () => now,
      );
      final handler = IapHttpHandler(
        service,
        authenticate: (r) => r.header('authorization')?.replaceFirst('Bearer ', ''),
      );

      // 1. Initialize checkout
      final initRes = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackCheckout,
          headers: const {'Authorization': 'Bearer alice'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                const PaystackCheckoutRequest(
                  productId: 'pro_monthly',
                  email: 'alice@example.com',
                  callbackUrl: 'https://app.example.com/done',
                ).toJson(),
              ),
            ),
          ),
        ),
      );
      expect(initRes.statusCode, 200);
      final checkout = PaystackCheckoutResponse.fromJson(
        jsonDecode(initRes.body) as Map<String, Object?>,
      );

      // 2. Verify checkout
      final verifyRes = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.verify,
          headers: const {'Authorization': 'Bearer alice'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                VerifyPurchaseRequest(
                  store: IapStore.paystack,
                  storeProductId: 'pro_monthly',
                  verificationData: checkout.reference,
                ).toJson(),
              ),
            ),
          ),
        ),
      );
      expect(verifyRes.statusCode, 200);
      final verified = VerifyPurchaseResponse.fromJson(
        jsonDecode(verifyRes.body) as Map<String, Object?>,
      );
      expect(verified.outcome, VerificationOutcome.verified);
      expect(verified.entitlements.isActive('pro'), isTrue);
      expect(verified.entitlements['pro']?.willRenew, isTrue);

      // 3. Invalid webhook signature -> 401
      final badBody = Uint8List.fromList(utf8.encode('{"event":"charge.success","data":{}}'));
      final badHook = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackWebhook,
          headers: const {'x-paystack-signature': 'deadbeef'},
          body: badBody,
        ),
      );
      expect(badHook.statusCode, 401);

      // 4. Renewal charge.success webhook extends expiry
      now = now.add(const Duration(days: 30));
      nextPayment = now.add(const Duration(days: 30));
      final renewalBody = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'event': 'charge.success',
            'data': {
              'id': 888,
              'reference': 'ren_ref_2',
              'status': 'success',
              'paid_at': now.toIso8601String(),
              'plan': {'plan_code': 'PLN_monthly'},
              'customer': {'id': 9, 'customer_code': 'CUS_e2e'},
            },
          }),
        ),
      );
      final hookRes = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackWebhook,
          headers: {'x-paystack-signature': signWebhook(renewalBody)},
          body: renewalBody,
        ),
      );
      expect(hookRes.statusCode, 200);
      final afterRenewal = await service.entitlements('alice');
      expect(afterRenewal.isActive('pro'), isTrue);
      expect(afterRenewal['pro']?.expiresAt, nextPayment);

      // 5. Manage link
      final linkRes = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackManage,
          headers: const {'Authorization': 'Bearer alice'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                const PaystackManageRequest(productId: 'pro_monthly').toJson(),
              ),
            ),
          ),
        ),
      );
      expect(linkRes.statusCode, 200);
      expect(
        PaystackManageResponse.fromJson(
          jsonDecode(linkRes.body) as Map<String, Object?>,
        ).manageUrl,
        'https://paystack.com/manage/SUB_e2e',
      );

      // 6. Cancel subscription -> remains active until period end, willRenew false
      final cancelRes = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackManage,
          headers: const {'Authorization': 'Bearer alice'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                const PaystackManageRequest(
                  productId: 'pro_monthly',
                  cancel: true,
                ).toJson(),
              ),
            ),
          ),
        ),
      );
      expect(cancelRes.statusCode, 200);
      final managed = PaystackManageResponse.fromJson(
        jsonDecode(cancelRes.body) as Map<String, Object?>,
      );
      expect(managed.entitlements.isActive('pro'), isTrue);
      expect(managed.entitlements['pro']?.willRenew, isFalse);

      // 7. Refund webhook revokes subscription
      final refundBody = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'event': 'refund.processed',
            'data': {
              'id': 990,
              'transaction_reference': checkout.reference,
              'status': 'processed',
            },
          }),
        ),
      );
      final refundHook = await handler.handle(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.paystackWebhook,
          headers: {'x-paystack-signature': signWebhook(refundBody)},
          body: refundBody,
        ),
      );
      expect(refundHook.statusCode, 200);
      expect((await service.entitlements('alice')).isActive('pro'), isFalse);
    });

    test('forwards subaccount, split_code, transaction_charge and bearer on checkout', () async {
      final initBodies = <Map<String, Object?>>[];
      final client = MockClient((req) async {
        if (req.method == 'POST' && req.url.path == '/transaction/initialize') {
          final decoded = (jsonDecode(req.body) as Map).cast<String, Object?>();
          initBodies.add(decoded);
          return http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'authorization_url': 'https://checkout.paystack.com/auth_sub',
                'access_code': 'ac_sub',
                'reference': decoded['reference'],
              },
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final module = PaystackModule(
        secretKey: secret,
        subaccount: 'ACCT_default',
        transactionCharge: 1000,
        bearer: 'subaccount',
        httpClient: client,
        clock: () => now,
      );

      final session = CheckoutSession(
        reference: 'iapk_subacct_1',
        userId: 'u1',
        productId: 'coins_100',
        quantity: 1,
        email: 'u1@example.com',
        createdAt: now,
        amount: 50000,
        currency: 'NGN',
      );

      await module.initializeCheckout(session, catalog.byId('coins_100')!);
      expect(initBodies.last['subaccount'], 'ACCT_default');
      expect(initBodies.last['transaction_charge'], 1000);
      expect(initBodies.last['bearer'], 'subaccount');
      expect(initBodies.last.containsKey('split_code'), isFalse);

      const perProductSub = ProductDefinition(
        id: 'coins_partner',
        type: ProductType.consumable,
        credits: CreditGrant(currency: 'coins', amount: 100),
        paystack: PaystackProductConfig.oneTime(
          amount: 50000,
          currency: 'NGN',
          subaccount: 'ACCT_override',
          transactionCharge: 2500,
          bearer: 'account',
        ),
      );
      await module.initializeCheckout(session, perProductSub);
      expect(initBodies.last['subaccount'], 'ACCT_override');
      expect(initBodies.last['transaction_charge'], 2500);
      expect(initBodies.last['bearer'], 'account');
      expect(initBodies.last.containsKey('split_code'), isFalse);

      const perProductSplit = ProductDefinition(
        id: 'coins_split',
        type: ProductType.consumable,
        credits: CreditGrant(currency: 'coins', amount: 100),
        paystack: PaystackProductConfig.oneTime(
          amount: 50000,
          currency: 'NGN',
          splitCode: 'SPL_override',
        ),
      );
      await module.initializeCheckout(session, perProductSplit);
      expect(initBodies.last['split_code'], 'SPL_override');
      expect(initBodies.last.containsKey('subaccount'), isFalse);
      expect(initBodies.last.containsKey('transaction_charge'), isFalse);
      expect(initBodies.last.containsKey('bearer'), isFalse);

      final blankModule = PaystackModule(
        secretKey: secret,
        subaccount: '   ',
        splitCode: '',
        bearer: ' ',
        httpClient: client,
        clock: () => now,
      );
      await blankModule.initializeCheckout(session, catalog.byId('coins_100')!);
      expect(initBodies.last.containsKey('subaccount'), isFalse);
      expect(initBodies.last.containsKey('split_code'), isFalse);
      expect(initBodies.last.containsKey('bearer'), isFalse);
    });

    test('validates subaccount arguments and stores subaccount_code on verify', () async {
      expect(
        () => PaystackModule(
          secretKey: secret,
          subaccount: 'ACCT_a',
          splitCode: 'SPL_b',
        ),
        throwsArgumentError,
      );
      expect(
        () => PaystackModule(
          secretKey: secret,
          subaccount: 'ACCT_a',
          bearer: 'customer',
        ),
        throwsArgumentError,
      );
      expect(
        () => PaystackModule(
          secretKey: secret,
          subaccount: 'ACCT_a',
          transactionCharge: -1,
        ),
        throwsArgumentError,
      );

      final repo = InMemoryIapRepository();
      await repo.saveCheckoutSession(
        CheckoutSession(
          reference: 'ref_sub_verify',
          userId: 'u1',
          productId: 'coins_100',
          quantity: 1,
          email: 'u1@example.com',
          createdAt: now,
          amount: 50000,
          currency: 'NGN',
        ),
      );

      final module = PaystackModule(
        secretKey: secret,
        subaccount: 'ACCT_verify_1',
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': true,
              'data': {
                'id': 77,
                'reference': 'ref_sub_verify',
                'status': 'success',
                'amount': 50000,
                'currency': 'NGN',
                'domain': 'live',
                'paid_at': now.toIso8601String(),
                'customer': {'customer_code': 'CUS_1'},
                'subaccount': {'subaccount_code': 'ACCT_verify_1'},
                'metadata': {
                  'iap_kit': {
                    'user_id': 'u1',
                    'product_id': 'coins_100',
                    'quantity': 1,
                    'reference': 'ref_sub_verify',
                  },
                },
              },
            }),
            200,
          ),
        ),
        clock: () => now,
      );

      final verified = await module.verify(
        const VerifyPurchaseRequest(
          store: IapStore.paystack,
          storeProductId: 'coins_100',
          verificationData: 'ref_sub_verify',
        ),
        VerificationContext(
          userId: 'u1',
          expectedAccountToken: AccountToken.forUser('u1'),
          catalog: catalog,
          repository: repo,
          now: now,
        ),
      );
      expect(verified.record.state, PurchaseState.active);
      expect(verified.record.storeData['subaccount_code'], 'ACCT_verify_1');
    });
  });
}
