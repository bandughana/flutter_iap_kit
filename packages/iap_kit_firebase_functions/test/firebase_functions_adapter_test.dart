import 'dart:convert';
import 'dart:typed_data';

import 'package:firebase_functions/firebase_functions.dart';
import 'package:iap_kit_firebase_functions/iap_kit_firebase_functions.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

void main() {
  group('iap_kit_firebase_functions', () {
    late InMemoryIapRepository repo;
    late _FakeAppStoreGateway apple;
    late _FakePaystackGateway paystack;
    late IapService service;
    late IapHttpHandler httpHandler;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 10, 12, 0);
      repo = InMemoryIapRepository();
      apple = _FakeAppStoreGateway(now);
      paystack = _FakePaystackGateway();

      final catalog = ProductCatalog([
        const ProductDefinition(
          id: 'pro_monthly',
          type: ProductType.subscription,
          entitlements: {'pro'},
          appStoreProductId: 'ios.pro.monthly',
          paystack: PaystackProductConfig.subscription(planCode: 'PLN_m'),
        ),
      ]);

      service = IapService(
        catalog: catalog,
        repository: repo,
        appStore: apple,
        paystack: paystack,
        clock: () => now,
      );
      httpHandler = IapHttpHandler(
        service,
        authenticate: (req) =>
            req.header('authorization') == 'Bearer fb-tok' ? 'fb-uid-1' : null,
      );
    });

    test('iapShelfHandler preserves raw webhook bytes and strips prefix', () async {
      final shelfHandler = iapShelfHandler(httpHandler, stripPrefix: '/iap');

      const rawBody = '{ "event" : "charge.success" , "data" : {} }';
      final webhookReq = shelf.Request(
        'POST',
        Uri.parse('https://fn.run.app/iap/webhooks/paystack'),
        headers: const {
          'content-type': 'application/json',
          'x-paystack-signature': 'sig-fb',
        },
        body: rawBody,
      );
      final webhookRes = await shelfHandler(webhookReq);
      expect(webhookRes.statusCode, 200);
      expect(utf8.decode(paystack.lastWebhookBytes!), rawBody);

      final unauth = await shelfHandler(
        shelf.Request('GET', Uri.parse('https://fn.run.app/iap/entitlements')),
      );
      expect(unauth.statusCode, 401);

      final verify = await shelfHandler(
        shelf.Request(
          'POST',
          Uri.parse('https://fn.run.app/iap/verify'),
          headers: const {
            'authorization': 'Bearer fb-tok',
            'content-type': 'application/json',
          },
          body: jsonEncode(
            const VerifyPurchaseRequest(
              store: IapStore.appStore,
              storeProductId: 'ios.pro.monthly',
              verificationData: 'jws-fb',
            ).toJson(),
          ),
        ),
      );
      expect(verify.statusCode, 200);
      final decoded = VerifyPurchaseResponse.fromJson(
        jsonDecode(await verify.readAsString()) as Map<String, Object?>,
      );
      expect(decoded.entitlements.isActive('pro'), isTrue);
    });

    test('IapFirebaseCallables enforces auth, executes RPCs & maps errors', () async {
      final callables = IapFirebaseCallables(service);
      final callableRes = CallableResponse<Map<String, dynamic>>(
        acceptsStreaming: false,
      );

      CallableRequest<Object?> makeReq(Object? data, {String? uid}) =>
          CallableRequest<Object?>(
            shelf.Request('POST', Uri.parse('https://fn.run.app/call')),
            data,
            null,
            auth: uid == null ? null : AuthData(uid: uid),
          );

      // Unauthenticated -> 401 HttpResponseException
      await expectLater(
        callables.entitlements(makeReq(null), callableRes),
        throwsA(
          isA<HttpResponseException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having((e) => e.status, 'status', 'UNAUTHENTICATED'),
        ),
      );

      // Verify happy path
      final verifyResult = await callables.verify(
        makeReq(
          const VerifyPurchaseRequest(
            store: IapStore.appStore,
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-1',
          ).toJson(),
          uid: 'fb-uid-2',
        ),
        callableRes,
      );
      expect(
        VerifyPurchaseResponse.fromJson(verifyResult.data).entitlements.isActive('pro'),
        isTrue,
      );

      // Unknown product checkout -> 400 HttpResponseException
      await expectLater(
        callables.paystackCheckout(
          makeReq(
            const PaystackCheckoutRequest(
              productId: 'nonexistent',
              email: 'a@b.com',
            ).toJson(),
            uid: 'fb-uid-2',
          ),
          callableRes,
        ),
        throwsA(
          isA<HttpResponseException>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.status, 'status', 'INVALID_ARGUMENT'),
        ),
      );
    });
  });
}

class _FakeAppStoreGateway implements AppStoreGateway {
  _FakeAppStoreGateway(this.now);
  final DateTime now;

  @override
  IapStore get store => IapStore.appStore;

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) async => StoreVerification(
    PurchaseRecord(
      key: 'app_store:orig_fb',
      store: IapStore.appStore,
      productId: 'pro_monthly',
      storeProductId: 'ios.pro.monthly',
      type: ProductType.subscription,
      state: PurchaseState.active,
      purchasedAt: now,
      expiresAt: now.add(const Duration(days: 30)),
      autoRenewing: true,
      updatedAt: now,
    ),
  );

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) => throw UnimplementedError();

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) => throw UnimplementedError();
}

class _FakePaystackGateway implements PaystackGateway {
  Uint8List? lastWebhookBytes;

  @override
  IapStore get store => IapStore.paystack;

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    lastWebhookBytes = request.body;
    return const StoreNotification(eventId: 'ps-fb-1', type: 'charge.success');
  }

  @override
  Future<PurchaseRecord> cancel(PurchaseRecord record) =>
      throw UnimplementedError();

  @override
  Future<PaystackCheckoutResponse> initializeCheckout(
    CheckoutSession session,
    ProductDefinition product, {
    String? callbackUrl,
  }) => throw UnimplementedError();

  @override
  Future<List<PaystackProductInfo>> listProducts(ProductCatalog catalog) =>
      throw UnimplementedError();

  @override
  Future<String> manageLink(PurchaseRecord record) =>
      throw UnimplementedError();

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) => throw UnimplementedError();

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) => throw UnimplementedError();
}
