import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:iap_kit_server/src/apple/x509_ec.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:test/test.dart';

void main() {
  final fixturesDir = Directory('test/fixtures/apple').existsSync()
      ? Directory('test/fixtures/apple')
      : Directory('packages/iap_kit_server/test/fixtures/apple');

  Uint8List readDer(String name) =>
      File('${fixturesDir.path}/$name').readAsBytesSync();

  String readText(String name) =>
      File('${fixturesDir.path}/$name').readAsStringSync();

  late Uint8List rootDer;
  late Uint8List untrustedRootDer;
  late Uint8List intermediateDer;
  late Uint8List intermediateNoOidDer;
  late Uint8List leafDer;
  late Uint8List leafNoOidDer;
  late Uint8List leafShortDer;
  late ECPrivateKey leafPrivateKey;
  late String apiKeyPem;
  late ECPublicKey apiPublicKey;
  late DateTime now;
  late ProductCatalog catalog;

  setUpAll(() {
    rootDer = readDer('root.der');
    untrustedRootDer = readDer('untrusted_root.der');
    intermediateDer = readDer('intermediate.der');
    intermediateNoOidDer = readDer('intermediate_no_oid.der');
    leafDer = readDer('leaf.der');
    leafNoOidDer = readDer('leaf_no_oid.der');
    leafShortDer = readDer('leaf_short.der');
    leafPrivateKey = parseEcPrivateKeyPem(readText('leaf.p8'));
    apiKeyPem = readText('api_key.p8');
    apiPublicKey = parseEcPublicKeyPem(readText('api_key_pub.pem'));
  });

  setUp(() {
    now = DateTime.now().toUtc();
    catalog = ProductCatalog([
      const ProductDefinition(
        id: 'pro_monthly',
        type: ProductType.subscription,
        entitlements: {'pro'},
        appStoreProductId: 'com.test.pro.monthly',
      ),
      const ProductDefinition(
        id: 'pro_lifetime',
        type: ProductType.nonConsumable,
        entitlements: {'pro'},
        appStoreProductId: 'com.test.pro.lifetime',
      ),
      const ProductDefinition(
        id: 'coins_100',
        type: ProductType.consumable,
        credits: CreditGrant(currency: 'coins', amount: 100),
        appStoreProductId: 'com.test.coins.100',
      ),
    ]);
  });

  String signJws(
    Map<String, Object?> payload, {
    List<Uint8List>? chain,
    String alg = 'ES256',
    Map<String, Object?> extraHeader = const {},
  }) {
    final certs = chain ?? [leafDer, intermediateDer, rootDer];
    final header = {
      'alg': alg,
      'x5c': [for (final c in certs) base64Encode(c)],
      ...extraHeader,
    };
    final h = encodeBase64Url(utf8.encode(jsonEncode(header)));
    final p = encodeBase64Url(utf8.encode(jsonEncode(payload)));
    final signingInput = '$h.$p';
    final sig = signEs256(
      Uint8List.fromList(ascii.encode(signingInput)),
      leafPrivateKey,
    );
    return '$signingInput.${encodeBase64Url(sig)}';
  }

  Map<String, Object?> txPayload({
    String transactionId = 'tx_100',
    String originalTransactionId = 'orig_100',
    String productId = 'com.test.pro.monthly',
    String type = 'Auto-Renewable Subscription',
    String bundleId = 'com.test.app',
    String environment = 'Production',
    int? expiresDateMs,
    int? revocationDateMs,
    int? revocationReason,
    int? offerType,
    String? appAccountToken,
    int quantity = 1,
  }) => {
    'transactionId': transactionId,
    'originalTransactionId': originalTransactionId,
    'bundleId': bundleId,
    'productId': productId,
    'purchaseDate': now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
    'originalPurchaseDate':
        now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
    'expiresDate': ?expiresDateMs,
    'quantity': quantity,
    'type': type,
    'environment': environment,
    'signedDate': now.millisecondsSinceEpoch,
    'revocationDate': ?revocationDateMs,
    'revocationReason': ?revocationReason,
    'offerType': ?offerType,
    'appAccountToken': ?appAccountToken,
    'storefront': 'USA',
  };

  Map<String, Object?> renewalPayload({
    String originalTransactionId = 'orig_100',
    String productId = 'com.test.pro.monthly',
    int autoRenewStatus = 1,
    int? gracePeriodExpiresDateMs,
    String environment = 'Production',
  }) => {
    'originalTransactionId': originalTransactionId,
    'productId': productId,
    'autoRenewProductId': productId,
    'autoRenewStatus': autoRenewStatus,
    'gracePeriodExpiresDate': ?gracePeriodExpiresDateMs,
    'signedDate': now.millisecondsSinceEpoch,
    'environment': environment,
  };

  AppStoreModule makeModule(
    http.Client client, {
    AppStoreEnvironmentPolicy environments =
        AppStoreEnvironmentPolicy.productionWithSandboxFallback,
    int? appAppleId = 999888,
  }) => AppStoreModule(
    bundleId: 'com.test.app',
    appAppleId: appAppleId,
    apiKey: AppStoreServerApiKey(
      issuerId: 'issuer-uuid-1',
      keyId: 'KEY1234567',
      privateKeyPem: apiKeyPem,
    ),
    environments: environments,
    trustedRootCertificatesDer: [rootDer],
    httpClient: client,
    clock: () => now,
  );

  group('Apple Root CA G3 embedded fixture', () {
    test('embedded Apple Root CA G3 parses cleanly as EC P-384 CA', () {
      final parsed = ParsedX509Certificate.fromDer(appleRootCaG3Der);
      expect(parsed.curveOid, AppleX509Oids.secp384r1);
      expect(parsed.isCa, isTrue);
      expect(verifyCertificateSignature(parsed, parsed), isTrue);
    });
  });

  group('AppStoreSignedDataVerifier', () {
    test('verifies valid JWS and rejects tampered / invalid chains', () {
      final verifier = AppStoreSignedDataVerifier(
        bundleId: 'com.test.app',
        appAppleId: 999888,
        environments: AppStoreEnvironmentPolicy.productionWithSandboxFallback,
        trustedRootCertificatesDer: [rootDer],
        clock: () => now,
      );

      final validJws = signJws(txPayload());
      final decoded = verifier.verifyTransaction(validJws);
      expect(decoded['transactionId'], 'tx_100');

      // Tampered payload
      final parts = validJws.split('.');
      final tamperedPayload = encodeBase64Url(
        utf8.encode(jsonEncode(txPayload(transactionId: 'tx_hacked'))),
      );
      expect(
        () => verifier.verifyTransaction('${parts[0]}.$tamperedPayload.${parts[2]}'),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Untrusted root
      expect(
        () => verifier.verifyTransaction(
          signJws(txPayload(), chain: [leafDer, intermediateDer, untrustedRootDer]),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Missing leaf OID
      expect(
        () => verifier.verifyTransaction(
          signJws(txPayload(), chain: [leafNoOidDer, intermediateDer, rootDer]),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Missing intermediate OID
      expect(
        () => verifier.verifyTransaction(
          signJws(txPayload(), chain: [leafDer, intermediateNoOidDer, rootDer]),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Expired cert at signedDate
      final expiredVerifier = AppStoreSignedDataVerifier(
        bundleId: 'com.test.app',
        trustedRootCertificatesDer: [rootDer],
        clock: () => now.add(const Duration(days: 10)),
      );
      final oldSignedPayload = txPayload()
        ..['signedDate'] =
            now.add(const Duration(days: 10)).millisecondsSinceEpoch;
      expect(
        () => expiredVerifier.verifyTransaction(
          signJws(oldSignedPayload, chain: [leafShortDer, intermediateDer, rootDer]),
        ),
        throwsA(
          isA<StoreException>().having(
            (e) => e.code,
            'code',
            IapErrorCodes.invalidSignature,
          ),
        ),
      );

      // Wrong bundleId -> wrongApp
      expect(
        () => verifier.verifyTransaction(signJws(txPayload(bundleId: 'com.other.app'))),
        throwsA(
          isA<StoreException>().having((e) => e.code, 'code', IapErrorCodes.wrongApp),
        ),
      );

      // Crit header rejected
      expect(
        () => verifier.verifyTransaction(
          signJws(txPayload(), extraHeader: {'crit': ['exp']}),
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
  });

  group('AppStoreServerApiClient JWT & Sandbox Fallback', () {
    test('signs ES256 API JWT verifiable with .p8 public key and caches token', () {
      final client = AppStoreServerApiClient(
        bundleId: 'com.test.app',
        apiKey: AppStoreServerApiKey(
          issuerId: 'issuer-uuid-1',
          keyId: 'KEY1234567',
          privateKeyPem: apiKeyPem,
        ),
        clock: () => now,
      );
      final jwt = client.bearerToken();
      expect(client.bearerToken(), jwt); // cached

      final parts = jwt.split('.');
      expect(parts.length, 3);
      final header =
          jsonDecode(utf8.decode(decodeBase64Url(parts[0]))) as Map<String, Object?>;
      final claims =
          jsonDecode(utf8.decode(decodeBase64Url(parts[1]))) as Map<String, Object?>;
      expect(header['alg'], 'ES256');
      expect(header['kid'], 'KEY1234567');
      expect(claims['aud'], 'appstoreconnect-v1');
      expect(claims['bid'], 'com.test.app');
      expect(claims['iss'], 'issuer-uuid-1');

      final ok = verifyEs256JwsSignature(
        Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}')),
        decodeBase64Url(parts[2]),
        apiPublicKey,
      );
      expect(ok, isTrue);

      client.close();
    });

    test('falls back from production 4040010 to sandbox API', () async {
      final requestedHosts = <String>[];
      final futureExpiry = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      final mockHttp = MockClient((req) async {
        requestedHosts.add(req.url.host);
        if (req.url.host == 'api.storekit.itunes.apple.com') {
          return http.Response(
            jsonEncode({'errorCode': 4040010, 'errorMessage': 'Not found'}),
            404,
          );
        }
        if (req.url.path == '/inApps/v1/transactions/tx_sbx') {
          return http.Response(
            jsonEncode({
              'signedTransactionInfo': signJws(
                txPayload(
                  transactionId: 'tx_sbx',
                  originalTransactionId: 'orig_sbx',
                  environment: 'Sandbox',
                  expiresDateMs: futureExpiry,
                ),
              ),
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'environment': 'Sandbox',
            'bundleId': 'com.test.app',
            'data': [
              {
                'lastTransactions': [
                  {
                    'originalTransactionId': 'orig_sbx',
                    'status': 1,
                    'signedTransactionInfo': signJws(
                      txPayload(
                        transactionId: 'tx_sbx',
                        originalTransactionId: 'orig_sbx',
                        environment: 'Sandbox',
                        expiresDateMs: futureExpiry,
                      ),
                    ),
                    'signedRenewalInfo': signJws(
                      renewalPayload(
                        originalTransactionId: 'orig_sbx',
                        environment: 'Sandbox',
                      ),
                    ),
                  },
                ],
              },
            ],
          }),
          200,
        );
      });

      final module = makeModule(mockHttp);
      // Legacy / transactionId-only request (non-JWS) forces API lookup starting in prod
      final res = await module.verify(
        const VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'com.test.pro.monthly',
          verificationData: 'legacy-receipt',
          transactionId: 'tx_sbx',
        ),
        VerificationContext(
          userId: 'u1',
          expectedAccountToken: AccountToken.forUser('u1'),
          catalog: catalog,
          repository: InMemoryIapRepository(),
          now: now,
        ),
      );
      expect(requestedHosts, [
        'api.storekit.itunes.apple.com',
        'api.storekit-sandbox.itunes.apple.com',
        'api.storekit-sandbox.itunes.apple.com',
      ]);
      expect(res.record.isSandbox, isTrue);
      expect(res.record.state, PurchaseState.active);
    });
  });

  group('AppStoreModule verification & notifications', () {
    test('maps all 5 subscription statuses, non-consumables & consumables', () async {
      final token = AccountToken.forUser('u1');
      final futureMs = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      final graceMs = now.add(const Duration(days: 3)).millisecondsSinceEpoch;

      for (final (status, expectedState) in [
        (1, PurchaseState.active),
        (2, PurchaseState.expired),
        (3, PurchaseState.onHold),
        (4, PurchaseState.inGracePeriod),
        (5, PurchaseState.revoked),
      ]) {
        final jws = signJws(
          txPayload(
            expiresDateMs: futureMs,
            offerType: 1,
            appAccountToken: token,
          ),
        );
        final mockHttp = MockClient((req) async {
          if (req.url.path.contains('/transactions/')) {
            return http.Response(
              jsonEncode({'signedTransactionInfo': jws}),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'environment': 'Production',
              'bundleId': 'com.test.app',
              'data': [
                {
                  'lastTransactions': [
                    {
                      'originalTransactionId': 'orig_100',
                      'status': status,
                      'signedTransactionInfo': jws,
                      'signedRenewalInfo': signJws(
                        renewalPayload(gracePeriodExpiresDateMs: graceMs),
                      ),
                    },
                  ],
                },
              ],
            }),
            200,
          );
        });
        final module = makeModule(mockHttp);
        final res = await module.verify(
          VerifyPurchaseRequest(
            store: IapStore.appStore,
            storeProductId: 'com.test.pro.monthly',
            verificationData: jws,
          ),
          VerificationContext(
            userId: 'u1',
            expectedAccountToken: token,
            catalog: catalog,
            repository: InMemoryIapRepository(),
            now: now,
          ),
        );
        expect(res.record.key, 'app_store:orig_100');
        expect(res.record.state, expectedState);
        expect(res.record.isTrial, isTrue);
        expect(res.record.accountToken, token);
        if (status == 4) {
          expect(res.record.gracePeriodExpiresAt?.millisecondsSinceEpoch, graceMs);
        }
      }

      // Consumable is keyed by transactionId (not originalTransactionId)
      final coinJws = signJws(
        txPayload(
          transactionId: 'tx_coin_99',
          originalTransactionId: 'orig_coin_1',
          productId: 'com.test.coins.100',
          type: 'Consumable',
          quantity: 2,
        ),
      );
      final coinModule = makeModule(
        MockClient((req) async {
          return http.Response(jsonEncode({'signedTransactionInfo': coinJws}), 200);
        }),
      );
      final coinRes = await coinModule.verify(
        VerifyPurchaseRequest(
          store: IapStore.appStore,
          storeProductId: 'com.test.coins.100',
          verificationData: coinJws,
        ),
        VerificationContext(
          userId: 'u1',
          expectedAccountToken: token,
          catalog: catalog,
          repository: InMemoryIapRepository(),
          now: now,
        ),
      );
      expect(coinRes.record.key, 'app_store:tx_coin_99');
      expect(coinRes.record.type, ProductType.consumable);
      expect(coinRes.record.quantity, 2);
      expect(coinRes.record.state, PurchaseState.active);
    });

    test('parses V2 notifications (TEST, DID_RENEW, DID_FAIL_TO_RENEW, REFUND, REFUND_REVERSED)', () async {
      final module = makeModule(MockClient((_) async => http.Response('', 500)));
      final nCtx = NotificationContext(
        catalog: catalog,
        repository: InMemoryIapRepository(),
        now: now,
      );

      // TEST notification
      final testPayload = signJws({
        'notificationType': 'TEST',
        'notificationUUID': 'uuid-test-1',
        'signedDate': now.millisecondsSinceEpoch,
        'data': {
          'bundleId': 'com.test.app',
          'appAppleId': 999888,
          'environment': 'Production',
        },
      });
      final testNotif = await module.parseNotification(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List.fromList(utf8.encode(jsonEncode({'signedPayload': testPayload}))),
        ),
        nCtx,
      );
      expect(testNotif.isTest, isTrue);
      expect(testNotif.eventId, 'uuid-test-1');
      expect(testNotif.updates, isEmpty);

      // DID_RENEW
      final futureMs = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      final renewPayload = signJws({
        'notificationType': 'DID_RENEW',
        'notificationUUID': 'uuid-renew-1',
        'signedDate': now.millisecondsSinceEpoch,
        'data': {
          'bundleId': 'com.test.app',
          'appAppleId': 999888,
          'environment': 'Production',
          'status': 1,
          'signedTransactionInfo': signJws(txPayload(expiresDateMs: futureMs)),
          'signedRenewalInfo': signJws(renewalPayload(autoRenewStatus: 1)),
        },
      });
      final renewNotif = await module.parseNotification(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List.fromList(utf8.encode(jsonEncode({'signedPayload': renewPayload}))),
        ),
        nCtx,
      );
      expect(renewNotif.updates.single.record.state, PurchaseState.active);
      expect(renewNotif.updates.single.record.autoRenewing, isTrue);

      // DID_FAIL_TO_RENEW with GRACE_PERIOD subtype (without explicit status)
      final gracePayload = signJws({
        'notificationType': 'DID_FAIL_TO_RENEW',
        'subtype': 'GRACE_PERIOD',
        'notificationUUID': 'uuid-grace-1',
        'signedDate': now.millisecondsSinceEpoch,
        'data': {
          'bundleId': 'com.test.app',
          'appAppleId': 999888,
          'environment': 'Production',
          'signedTransactionInfo': signJws(txPayload(expiresDateMs: futureMs)),
          'signedRenewalInfo': signJws(
            renewalPayload(
              gracePeriodExpiresDateMs:
                  now.add(const Duration(days: 3)).millisecondsSinceEpoch,
            ),
          ),
        },
      });
      final graceNotif = await module.parseNotification(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List.fromList(utf8.encode(jsonEncode({'signedPayload': gracePayload}))),
        ),
        nCtx,
      );
      expect(graceNotif.updates.single.record.state, PurchaseState.inGracePeriod);

      // REFUND -> revoked
      final refundPayload = signJws({
        'notificationType': 'REFUND',
        'notificationUUID': 'uuid-refund-1',
        'signedDate': now.millisecondsSinceEpoch,
        'data': {
          'bundleId': 'com.test.app',
          'appAppleId': 999888,
          'environment': 'Production',
          'signedTransactionInfo': signJws(
            txPayload(
              expiresDateMs: futureMs,
              revocationDateMs: now.millisecondsSinceEpoch,
              revocationReason: 1,
            ),
          ),
        },
      });
      final refundNotif = await module.parseNotification(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List.fromList(utf8.encode(jsonEncode({'signedPayload': refundPayload}))),
        ),
        nCtx,
      );
      expect(refundNotif.updates.single.record.state, PurchaseState.revoked);
      expect(refundNotif.updates.single.record.revocationReason, '1');

      // REFUND_REVERSED -> active
      final revReversedPayload = signJws({
        'notificationType': 'REFUND_REVERSED',
        'notificationUUID': 'uuid-revrev-1',
        'signedDate': now.millisecondsSinceEpoch,
        'data': {
          'bundleId': 'com.test.app',
          'appAppleId': 999888,
          'environment': 'Production',
          'status': 1,
          'signedTransactionInfo': signJws(txPayload(expiresDateMs: futureMs)),
        },
      });
      final revReversedNotif = await module.parseNotification(
        IapHttpRequest(
          method: 'POST',
          path: IapApiPaths.appStoreWebhook,
          headers: const {},
          body: Uint8List.fromList(
            utf8.encode(jsonEncode({'signedPayload': revReversedPayload})),
          ),
        ),
        nCtx,
      );
      expect(revReversedNotif.updates.single.record.state, PurchaseState.active);
      expect(revReversedNotif.updates.single.record.revokedAt, isNull);
    });
  });
}
