import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/asymmetric/api.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/signers/rsa_signer.dart';
import 'package:test/test.dart';

void main() {
  final fixturesDir = Directory('test/fixtures/google').existsSync()
      ? Directory('test/fixtures/google')
      : Directory('packages/iap_kit_server/test/fixtures/google');

  late RSAPrivateKey rsaPrivate;
  late RSAPublicKey rsaPublic;
  late DateTime now;
  late ProductCatalog catalog;

  setUpAll(() {
    final pem = File('${fixturesDir.path}/oidc_rsa.pem').readAsStringSync();
    final stripped = pem
        .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
        .replaceAll(RegExp(r'-----END [^-]+-----'), '')
        .replaceAll(RegExp(r'\s+'), '');
    final der = Uint8List.fromList(base64Decode(stripped));
    final seq = ASN1Parser(der).nextObject() as ASN1Sequence;
    // PKCS#1 RSAPrivateKey: version(0), n(1), e(2), d(3), p(4), q(5)
    final n = (seq.elements[1] as ASN1Integer).valueAsBigInteger;
    final e = (seq.elements[2] as ASN1Integer).valueAsBigInteger;
    final d = (seq.elements[3] as ASN1Integer).valueAsBigInteger;
    final p = (seq.elements[4] as ASN1Integer).valueAsBigInteger;
    final q = (seq.elements[5] as ASN1Integer).valueAsBigInteger;
    rsaPrivate = RSAPrivateKey(n, d, p, q);
    rsaPublic = RSAPublicKey(n, e);
  });

  setUp(() {
    now = DateTime.utc(2026, 12, 10, 12, 0);
    catalog = ProductCatalog([
      const ProductDefinition(
        id: 'pro_monthly',
        type: ProductType.subscription,
        entitlements: {'pro'},
        googlePlayProductId: 'pro_sub',
        googlePlayBasePlanIds: {'monthly'},
      ),
      const ProductDefinition(
        id: 'pro_lifetime',
        type: ProductType.nonConsumable,
        entitlements: {'pro'},
        googlePlayProductId: 'pro_lifetime',
      ),
      const ProductDefinition(
        id: 'coins_100',
        type: ProductType.consumable,
        credits: CreditGrant(currency: 'coins', amount: 100),
        googlePlayProductId: 'coins_100',
      ),
    ]);
  });

  String b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

  List<int> bigIntBytes(BigInt value) {
    var v = value;
    final out = <int>[];
    while (v > BigInt.zero) {
      out.insert(0, (v & BigInt.from(0xff)).toInt());
      v >>= 8;
    }
    return out.isEmpty ? [0] : out;
  }

  String signOidcJwt(
    Map<String, Object?> claims, {
    String kid = 'key-1',
    String alg = 'RS256',
  }) {
    final h = b64u(utf8.encode(jsonEncode({'alg': alg, 'kid': kid, 'typ': 'JWT'})));
    final c = b64u(utf8.encode(jsonEncode(claims)));
    final input = '$h.$c';
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(true, PrivateKeyParameter<RSAPrivateKey>(rsaPrivate));
    final sig = signer.generateSignature(Uint8List.fromList(ascii.encode(input)));
    return '$input.${b64u(sig.bytes)}';
  }

  Map<String, Object?> jwksJson({String kid = 'key-1'}) => {
    'keys': [
      {
        'kty': 'RSA',
        'alg': 'RS256',
        'use': 'sig',
        'kid': kid,
        'n': b64u(bigIntBytes(rsaPublic.modulus!)),
        'e': b64u(bigIntBytes(rsaPublic.publicExponent!)),
      },
    ],
  };

  group('PubSubPushAuth', () {
    test('verifies RS256 OIDC JWT with JWKS caching and rejects bad tokens', () async {
      var jwksHits = 0;
      final jwksClient = MockClient((req) async {
        jwksHits++;
        return http.Response(
          jsonEncode(jwksJson()),
          200,
          headers: {'cache-control': 'public, max-age=300'},
        );
      });

      final auth = PubSubPushAuth.oidc(
        audience: 'https://api.example.com/iap/webhooks/google-play',
        serviceAccountEmail: 'push@proj.iam.gserviceaccount.com',
        httpClient: jwksClient,
        clock: () => now,
      );

      final iat = now.millisecondsSinceEpoch ~/ 1000;
      final goodJwt = signOidcJwt({
        'iss': 'https://accounts.google.com',
        'aud': 'https://api.example.com/iap/webhooks/google-play',
        'exp': iat + 3600,
        'iat': iat,
        'email': 'push@proj.iam.gserviceaccount.com',
        'email_verified': true,
      });

      await auth.verify(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.googlePlayWebhook,
          headers: {'Authorization': 'Bearer $goodJwt'},
          body: Uint8List(0),
        ),
      );
      // Second call uses cached JWKS
      await auth.verify(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.googlePlayWebhook,
          headers: {'Authorization': 'Bearer $goodJwt'},
          body: Uint8List(0),
        ),
      );
      expect(jwksHits, 1);

      // Bad audience
      final badAud = signOidcJwt({
        'iss': 'https://accounts.google.com',
        'aud': 'https://wrong.example.com',
        'exp': iat + 3600,
        'email': 'push@proj.iam.gserviceaccount.com',
        'email_verified': true,
      });
      await expectLater(
        auth.verify(
          IapHttpRequest(
            method: 'POST',
            path: IapApiPaths.googlePlayWebhook,
            headers: {'Authorization': 'Bearer $badAud'},
            body: Uint8List(0),
          ),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Bad email
      final badEmail = signOidcJwt({
        'iss': 'https://accounts.google.com',
        'aud': 'https://api.example.com/iap/webhooks/google-play',
        'exp': iat + 3600,
        'email': 'evil@other.iam.gserviceaccount.com',
        'email_verified': true,
      });
      await expectLater(
        auth.verify(
          IapHttpRequest(
            method: 'POST',
            path: IapApiPaths.googlePlayWebhook,
            headers: {'Authorization': 'Bearer $badEmail'},
            body: Uint8List(0),
          ),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Tampered JWT
      final parts = goodJwt.split('.');
      await expectLater(
        auth.verify(
          IapHttpRequest(
            method: 'POST',
            path: IapApiPaths.googlePlayWebhook,
            headers: {'Authorization': 'Bearer ${parts[0]}.${parts[1]}.AAAA'},
            body: Uint8List(0),
          ),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );
    });

    test('sharedSecretQueryToken checks query param', () async {
      final auth = PubSubPushAuth.sharedSecretQueryToken('secret-123');
      await auth.verify(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.googlePlayWebhook,
          headers: const {},
          body: Uint8List(0),
          query: const {'token': 'secret-123'},
        ),
      );
      await expectLater(
        auth.verify(
          IapHttpRequest(
            method: 'POST',
            path: IapApiPaths.googlePlayWebhook,
            headers: const {},
            body: Uint8List(0),
            query: const {'token': 'wrong'},
          ),
        ),
        throwsA(isA<StoreException>()),
      );
    });
  });

  group('GooglePlayModule subscriptions & one-time products', () {
    test('maps all subscription states, linkedPurchaseToken, basePlanId & acknowledge', () async {
      final futureIso = now.add(const Duration(days: 30)).toUtc().toIso8601String();
      final pastIso = now.subtract(const Duration(days: 1)).toUtc().toIso8601String();
      final token = AccountToken.forUser('u1');

      final cases = [
        ('SUBSCRIPTION_STATE_ACTIVE', futureIso, true, PurchaseState.active, true),
        ('SUBSCRIPTION_STATE_CANCELED', futureIso, false, PurchaseState.active, false),
        ('SUBSCRIPTION_STATE_CANCELED', pastIso, false, PurchaseState.expired, false),
        ('SUBSCRIPTION_STATE_IN_GRACE_PERIOD', futureIso, true, PurchaseState.inGracePeriod, true),
        ('SUBSCRIPTION_STATE_ON_HOLD', futureIso, true, PurchaseState.onHold, false),
        ('SUBSCRIPTION_STATE_PAUSED', futureIso, false, PurchaseState.paused, false),
        ('SUBSCRIPTION_STATE_PENDING', futureIso, true, PurchaseState.pending, false),
        ('SUBSCRIPTION_STATE_EXPIRED', pastIso, false, PurchaseState.expired, false),
        ('SUBSCRIPTION_STATE_PENDING_PURCHASE_CANCELED', pastIso, false, PurchaseState.expired, false),
      ];

      for (final (subState, expiry, autoRenew, expectedState, expectedRenew) in cases) {
        final acknowledgedPaths = <String>[];
        final client = MockClient((req) async {
          if (req.method == 'POST' && req.url.path.endsWith(':acknowledge')) {
            acknowledgedPaths.add(req.url.path);
            return http.Response('', 204);
          }
          return http.Response(
            jsonEncode({
              'startTime': now.subtract(const Duration(days: 5)).toIso8601String(),
              'subscriptionState': subState,
              'linkedPurchaseToken': 'old_tok_1',
              'testPurchase': <String, Object?>{},
              'acknowledgementState': 'ACKNOWLEDGEMENT_STATE_PENDING',
              'latestOrderId': 'GPA.111',
              'externalAccountIdentifiers': {'obfuscatedExternalAccountId': token},
              'lineItems': [
                {
                  'productId': 'pro_sub',
                  'expiryTime': expiry,
                  'autoRenewingPlan': {'autoRenewEnabled': autoRenew},
                  'offerDetails': {
                    'basePlanId': 'monthly',
                    'offerId': 'free-trial-7d',
                    'offerTags': ['trial'],
                  },
                },
              ],
            }),
            200,
          );
        });

        final module = GooglePlayModule(
          packageName: 'com.test.app',
          auth: GooglePlayAuth.client(client),
          pushAuth: PubSubPushAuth.insecureAllowAll(),
          clock: () => now,
        );

        final res = await module.verify(
          const VerifyPurchaseRequest(
            store: IapStore.googlePlay,
            storeProductId: 'pro_sub',
            verificationData: 'tok_sub_1',
          ),
          VerificationContext(
            userId: 'u1',
            expectedAccountToken: token,
            catalog: catalog,
            repository: InMemoryIapRepository(),
            now: now,
          ),
        );

        expect(res.record.key, 'google_play:tok_sub_1');
        expect(res.record.state, expectedState);
        expect(res.record.autoRenewing, expectedRenew);
        expect(res.record.linkedKey, 'google_play:old_tok_1');
        expect(res.record.accountToken, token);
        expect(res.record.isSandbox, isTrue);
        expect(res.record.isTrial, isTrue);

        if (res.afterGrant != null) {
          final updated = await res.afterGrant!(res.record);
          expect(updated.acknowledged, isTrue);
          expect(
            acknowledgedPaths,
            ['/androidpublisher/v3/applications/com.test.app/purchases/subscriptions/pro_sub/tokens/tok_sub_1:acknowledge'],
          );
        }
      }

      // Disallowed basePlanId -> unknownProduct
      final badPlanModule = GooglePlayModule(
        packageName: 'com.test.app',
        auth: GooglePlayAuth.client(
          MockClient((_) async => http.Response(
            jsonEncode({
              'startTime': now.toIso8601String(),
              'subscriptionState': 'SUBSCRIPTION_STATE_ACTIVE',
              'lineItems': [
                {
                  'productId': 'pro_sub',
                  'expiryTime': futureIso,
                  'offerDetails': {'basePlanId': 'yearly_not_listed'},
                },
              ],
            }),
            200,
          )),
        ),
        pushAuth: PubSubPushAuth.insecureAllowAll(),
        clock: () => now,
      );
      await expectLater(
        badPlanModule.verify(
          const VerifyPurchaseRequest(
            store: IapStore.googlePlay,
            storeProductId: 'pro_sub',
            verificationData: 'tok_bad_plan',
          ),
          VerificationContext(
            userId: 'u1',
            expectedAccountToken: token,
            catalog: catalog,
            repository: InMemoryIapRepository(),
            now: now,
          ),
        ),
        throwsA(
          isA<StoreException>().having((e) => e.code, 'code', IapErrorCodes.unknownProduct),
        ),
      );
    });

    test('verifies productsv2 consumables & consumes; falls back to v1', () async {
      final postPaths = <String>[];
      final v2Client = MockClient((req) async {
        if (req.method == 'POST') {
          postPaths.add(req.url.path);
          return http.Response('', 200);
        }
        return http.Response(
          jsonEncode({
            'kind': 'androidpublisher#productPurchaseV2',
            'orderId': 'GPA.222',
            'acknowledgementState': 'ACKNOWLEDGEMENT_STATE_PENDING',
            'purchaseStateContext': {'purchaseState': 'PURCHASED'},
            'purchaseCompletionTime': now.toIso8601String(),
            'productLineItem': [
              {
                'productId': 'coins_100',
                'productOfferDetails': {
                  'quantity': 3,
                  'consumptionState': 'CONSUMPTION_STATE_YET_TO_BE_CONSUMED',
                },
              },
            ],
          }),
          200,
        );
      });

      final module = GooglePlayModule(
        packageName: 'com.test.app',
        auth: GooglePlayAuth.client(v2Client),
        pushAuth: PubSubPushAuth.insecureAllowAll(),
        clock: () => now,
      );
      final res = await module.verify(
        const VerifyPurchaseRequest(
          store: IapStore.googlePlay,
          storeProductId: 'coins_100',
          verificationData: 'tok_coins',
        ),
        VerificationContext(
          userId: 'u1',
          expectedAccountToken: AccountToken.forUser('u1'),
          catalog: catalog,
          repository: InMemoryIapRepository(),
          now: now,
        ),
      );
      expect(res.record.state, PurchaseState.active);
      expect(res.record.quantity, 3);
      final after = await res.afterGrant!(res.record);
      expect(after.consumed, isTrue);
      expect(after.acknowledged, isTrue);
      expect(postPaths, [
        '/androidpublisher/v3/applications/com.test.app/purchases/products/coins_100/tokens/tok_coins:consume',
      ]);

      // Fallback to v1 when productsv2 returns 404
      final v1Client = MockClient((req) async {
        if (req.url.path.contains('/productsv2/')) {
          return http.Response('not enabled', 404);
        }
        if (req.method == 'POST' && req.url.path.endsWith(':acknowledge')) {
          return http.Response('', 204);
        }
        return http.Response(
          jsonEncode({
            'purchaseState': 0,
            'acknowledgementState': 0,
            'orderId': 'GPA.333',
            'purchaseTimeMillis': now.millisecondsSinceEpoch.toString(),
          }),
          200,
        );
      });
      final v1Module = GooglePlayModule(
        packageName: 'com.test.app',
        auth: GooglePlayAuth.client(v1Client),
        pushAuth: PubSubPushAuth.insecureAllowAll(),
        clock: () => now,
      );
      final v1Res = await v1Module.verify(
        const VerifyPurchaseRequest(
          store: IapStore.googlePlay,
          storeProductId: 'pro_lifetime',
          verificationData: 'tok_life',
        ),
        VerificationContext(
          userId: 'u1',
          expectedAccountToken: AccountToken.forUser('u1'),
          catalog: catalog,
          repository: InMemoryIapRepository(),
          now: now,
        ),
      );
      expect(v1Res.record.state, PurchaseState.active);
      expect((await v1Res.afterGrant!(v1Res.record)).acknowledged, isTrue);
    });
  });

  group('GooglePlayModule RTDN notifications', () {
    test('handles test, subscription renewal, and voided purchase RTDNs', () async {
      final repo = InMemoryIapRepository();
      await repo.upsertPurchase(
        PurchaseRecord(
          key: 'google_play:tok_void',
          userId: 'u1',
          store: IapStore.googlePlay,
          productId: 'coins_100',
          storeProductId: 'coins_100',
          type: ProductType.consumable,
          state: PurchaseState.active,
          purchasedAt: now.subtract(const Duration(hours: 2)),
          quantity: 2,
          creditsGranted: true,
          updatedAt: now.subtract(const Duration(hours: 2)),
        ),
      );

      final apiClient = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'startTime': now.toIso8601String(),
            'subscriptionState': 'SUBSCRIPTION_STATE_ACTIVE',
            'acknowledgementState': 'ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED',
            'lineItems': [
              {
                'productId': 'pro_sub',
                'expiryTime': now.add(const Duration(days: 30)).toIso8601String(),
                'autoRenewingPlan': {'autoRenewEnabled': true},
                'offerDetails': {'basePlanId': 'monthly'},
              },
            ],
          }),
          200,
        );
      });

      final module = GooglePlayModule(
        packageName: 'com.test.app',
        auth: GooglePlayAuth.client(apiClient),
        pushAuth: PubSubPushAuth.sharedSecretQueryToken('push-tok'),
        clock: () => now,
      );
      final nCtx = NotificationContext(catalog: catalog, repository: repo, now: now);

      IapHttpRequest rtdnReq(String msgId, Map<String, Object?> devNotif) {
        final data = base64Encode(utf8.encode(jsonEncode(devNotif)));
        return IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.googlePlayWebhook,
          headers: const {},
          query: const {'token': 'push-tok'},
          body: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'message': {'messageId': msgId, 'data': data},
                'subscription': 'projects/p/subscriptions/s',
              }),
            ),
          ),
        );
      }

      final testRes = await module.parseNotification(
        rtdnReq('m-test', {
          'version': '1.0',
          'packageName': 'com.test.app',
          'testNotification': {'version': '1.0'},
        }),
        nCtx,
      );
      expect(testRes.isTest, isTrue);

      final renewRes = await module.parseNotification(
        rtdnReq('m-renew', {
          'version': '1.0',
          'packageName': 'com.test.app',
          'subscriptionNotification': {
            'version': '1.0',
            'notificationType': 2,
            'purchaseToken': 'tok_renew',
          },
        }),
        nCtx,
      );
      expect(renewRes.type, 'SUBSCRIPTION_RENEWED');
      expect(renewRes.updates.single.record.state, PurchaseState.active);

      final voidRes = await module.parseNotification(
        rtdnReq('m-void', {
          'version': '1.0',
          'packageName': 'com.test.app',
          'eventTimeMillis': now.millisecondsSinceEpoch.toString(),
          'voidedPurchaseNotification': {
            'purchaseToken': 'tok_void',
            'orderId': 'GPA.999',
            'productType': 2,
            'refundType': 1,
          },
        }),
        nCtx,
      );
      expect(voidRes.type, 'VOIDED_PURCHASE');
      expect(voidRes.updates.single.record.state, PurchaseState.revoked);
      expect(voidRes.updates.single.record.quantity, 2);
      expect(voidRes.updates.single.record.revocationReason, 'full_refund');
    });
  });
}
