import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:iap_kit_relic/iap_kit_relic.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:relic/relic.dart';
import 'package:test/test.dart';

void main() {
  group('iap_kit_relic integration', () {
    late InMemoryIapRepository repo;
    late _FakeAppStoreGateway apple;
    late _FakePaystackGateway paystack;
    late RelicServer server;
    late Uri baseUri;
    late DateTime now;

    setUp(() async {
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

      final service = IapService(
        catalog: catalog,
        repository: repo,
        appStore: apple,
        paystack: paystack,
        clock: () => now,
      );
      final handler = IapHttpHandler(
        service,
        authenticate: bearerTokenAuthenticator(
          (token) => token == 'valid-jwt' ? 'user-relic' : null,
        ),
      );

      final app = RelicApp()..mountIapKit(handler, prefix: '/iap');
      server = await app.serve(address: InternetAddress.loopbackIPv4, port: 0);
      baseUri = Uri.parse('http://127.0.0.1:${server.port}/iap');
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('serves /entitlements (401 & 200) and /verify', () async {
      final unauth = await http.get(baseUri.replace(path: '/iap/entitlements'));
      expect(unauth.statusCode, 401);

      final verify = await http.post(
        baseUri.replace(path: '/iap/verify'),
        headers: const {
          'Authorization': 'Bearer valid-jwt',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(
          const VerifyPurchaseRequest(
            store: IapStore.appStore,
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-ok',
          ).toJson(),
        ),
      );
      expect(verify.statusCode, 200);
      final verified = VerifyPurchaseResponse.fromJson(
        jsonDecode(verify.body) as Map<String, Object?>,
      );
      expect(verified.outcome, VerificationOutcome.verified);
      expect(verified.entitlements.isActive('pro'), isTrue);

      final authed = await http.get(
        baseUri.replace(path: '/iap/entitlements'),
        headers: const {'Authorization': 'Bearer valid-jwt'},
      );
      expect(authed.statusCode, 200);
      expect(authed.headers['cache-control'], 'no-store');
      expect(
        EntitlementSnapshot.fromJson(
          jsonDecode(authed.body) as Map<String, Object?>,
        ).isActive('pro'),
        isTrue,
      );
    });

    test('passes verbatim raw webhook bytes without re-encoding', () async {
      // Formatting with irregular whitespace that jsonDecode->jsonEncode would alter.
      const rawPayload = '{  "event" : "charge.success" ,  "data" : { "id" : 1 } }';
      final resp = await http.post(
        baseUri.replace(path: '/iap/webhooks/paystack'),
        headers: const {
          'Content-Type': 'application/json',
          'x-paystack-signature': 'sig-1',
        },
        body: rawPayload,
      );
      expect(resp.statusCode, 200);
      expect(utf8.decode(paystack.lastWebhookBytes!), rawPayload);
      expect(paystack.lastWebhookSignature, 'sig-1');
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
      key: 'app_store:orig_relic',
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
  ) async => const StoreNotification(eventId: 'e1', type: 'TEST', isTest: true);
}

class _FakePaystackGateway implements PaystackGateway {
  Uint8List? lastWebhookBytes;
  String? lastWebhookSignature;

  @override
  IapStore get store => IapStore.paystack;

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    lastWebhookBytes = request.body;
    lastWebhookSignature = request.header('x-paystack-signature');
    return const StoreNotification(eventId: 'ps-1', type: 'charge.success');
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
