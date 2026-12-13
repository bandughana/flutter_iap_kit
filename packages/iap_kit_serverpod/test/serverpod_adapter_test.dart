import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:iap_kit_serverpod/iap_kit_serverpod.dart';
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';

void main() {
  group('IapEndpointMixin', () {
    late InMemoryIapRepository repo;
    late _FakeAppStoreGateway apple;
    late _FakePaystackGateway paystack;
    late IapService service;
    late _BillingEndpoint endpoint;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 10, 12, 0);
      repo = InMemoryIapRepository();
      apple = _FakeAppStoreGateway(now);
      paystack = _FakePaystackGateway(now);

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
        paystackCallbackUrls: ['https://app.example.com/callback'],
        clock: () => now,
      );
      endpoint = _BillingEndpoint(service);
    });

    test('rejects unauthenticated callers with 401 IapEndpointException', () async {
      final unauthed = _FakeSession();

      await expectLater(
        endpoint.entitlements(unauthed),
        throwsA(
          isA<IapEndpointException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having((e) => e.code, 'code', IapErrorCodes.unauthenticated),
        ),
      );
      await expectLater(
        endpoint.verify(unauthed, '{}'),
        throwsA(
          isA<IapEndpointException>()
              .having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
    });

    test('verifies purchase and serves entitlements & paystack RPCs', () async {
      final authed = _FakeSession(
        authenticated: AuthenticationInfo(
          'user-sp-1',
          const {},
          authId: 'auth-1',
        ),
      );

      final verifyJson = await endpoint.verify(
        authed,
        jsonEncode(
          const VerifyPurchaseRequest(
            store: IapStore.appStore,
            storeProductId: 'ios.pro.monthly',
            verificationData: 'jws-ok',
          ).toJson(),
        ),
      );
      final verifyRes = VerifyPurchaseResponse.fromJson(
        jsonDecode(verifyJson) as Map<String, Object?>,
      );
      expect(verifyRes.outcome, VerificationOutcome.verified);
      expect(verifyRes.finishTransaction, isTrue);
      expect(verifyRes.entitlements.isActive('pro'), isTrue);

      final entJson = await endpoint.entitlements(authed);
      final snap = EntitlementSnapshot.fromJson(
        jsonDecode(entJson) as Map<String, Object?>,
      );
      expect(snap.isActive('pro'), isTrue);

      final productsJson = await endpoint.paystackProducts(authed);
      final products = PaystackProductsResponse.fromJson(
        jsonDecode(productsJson) as Map<String, Object?>,
      );
      expect(products.products.single.productId, 'pro_monthly');

      final paystackUser = _FakeSession(
        authenticated: AuthenticationInfo(
          'user-sp-2',
          const {},
          authId: 'auth-2',
        ),
      );

      final checkoutJson = await endpoint.paystackCheckout(
        paystackUser,
        jsonEncode(
          const PaystackCheckoutRequest(
            productId: 'pro_monthly',
            email: 'user@example.com',
            callbackUrl: 'https://app.example.com/callback',
          ).toJson(),
        ),
      );
      final checkout = PaystackCheckoutResponse.fromJson(
        jsonDecode(checkoutJson) as Map<String, Object?>,
      );
      expect(checkout.reference, 'ref-sp-1');

      // Seed a Paystack purchase record so manage/cancel finds it.
      await repo.upsertPurchase(
        PurchaseRecord(
          key: 'paystack:ref-sp-1',
          aliases: const {'paystack:sub:SUB_sp_1'},
          userId: 'user-sp-2',
          store: IapStore.paystack,
          productId: 'pro_monthly',
          storeProductId: 'pro_monthly',
          type: ProductType.subscription,
          state: PurchaseState.active,
          purchasedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
          autoRenewing: true,
          updatedAt: now,
        ),
      );

      final manageJson = await endpoint.paystackManage(
        paystackUser,
        jsonEncode(
          const PaystackManageRequest(productId: 'pro_monthly').toJson(),
        ),
      );
      final manage = PaystackManageResponse.fromJson(
        jsonDecode(manageJson) as Map<String, Object?>,
      );
      expect(manage.manageUrl, contains('paystack.com/manage'));
    });

    test('rejects malformed JSON with 400 IapEndpointException', () async {
      final authed = _FakeSession(
        authenticated: AuthenticationInfo(
          'user-sp-1',
          const {},
          authId: 'auth-1',
        ),
      );

      await expectLater(
        endpoint.verify(authed, 'not-json'),
        throwsA(
          isA<IapEndpointException>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.code, 'code', IapErrorCodes.badRequest),
        ),
      );
      await expectLater(
        endpoint.verify(authed, '[]'),
        throwsA(
          isA<IapEndpointException>()
              .having((e) => e.statusCode, 'statusCode', 400),
        ),
      );
    });
  });

  group('Serverpod WebServer adapter', () {
    test('mounts routes & webhooks and preserves verbatim raw bytes + session auth', () async {
      final now = DateTime.utc(2026, 12, 10, 12, 0);
      final repo = InMemoryIapRepository();
      final paystack = _FakePaystackGateway(now);
      final catalog = ProductCatalog([
        const ProductDefinition(
          id: 'pro_monthly',
          type: ProductType.subscription,
          entitlements: {'pro'},
          paystack: PaystackProductConfig.subscription(planCode: 'PLN_m'),
        ),
      ]);
      final service = IapService(
        catalog: catalog,
        repository: repo,
        paystack: paystack,
        clock: () => now,
      );
      final handler = IapHttpHandler(
        service,
        authenticate: serverpodSessionAuthenticator(
          fallback: (req) =>
              req.header('x-fallback-token') == 'ok' ? 'fallback-user' : null,
        ),
      );

      final fakeWebServer = _RecordingWebServer();
      mountIapKitRoutes(fakeWebServer, handler, prefix: '/iap');
      expect(fakeWebServer.routes, hasLength(8));
      expect(
        fakeWebServer.routes.map((r) => '${r.mountPath}${r.route.path}'),
        containsAll([
          '/iap/verify',
          '/iap/entitlements',
          '/iap/paystack/products',
          '/iap/paystack/checkout',
          '/iap/paystack/manage',
          '/iap/webhooks/app-store',
          '/iap/webhooks/google-play',
          '/iap/webhooks/paystack',
        ]),
      );

      final webhookOnly = _RecordingWebServer();
      mountIapKitWebhooks(webhookOnly, handler, prefix: '/');
      expect(webhookOnly.routes, hasLength(3));

      // Verify serverpodSessionAuthenticator reads Session.authenticated and fallback safely.
      final app = RelicApp();
      final sessionWithAuth = _FakeSession(
        authenticated: AuthenticationInfo(
          'sp-session-user',
          const {},
          authId: 'auth-sp',
        ),
      );
      app.get('/iap/entitlements', (Request request) {
        return handleServerpodIapRequest(
          request,
          handler,
          routePath: IapApiPaths.entitlements,
          session: sessionWithAuth,
        );
      });
      app.get('/iap/entitlements-fallback', (Request request) {
        return handleServerpodIapRequest(
          request,
          handler,
          routePath: IapApiPaths.entitlements,
          session: _FakeSession(),
        );
      });
      app.post('/iap/webhooks/paystack', (Request request) {
        return handleServerpodIapRequest(
          request,
          handler,
          routePath: IapApiPaths.paystackWebhook,
          session: _FakeSession(),
        );
      });

      final server = await app.serve(
        address: InternetAddress.loopbackIPv4,
        port: 0,
      );
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close(force: true);
      });

      final entRes = await _httpGet(
        client,
        Uri.parse('http://127.0.0.1:${server.port}/iap/entitlements'),
      );
      expect(entRes.statusCode, 200);
      final snap = EntitlementSnapshot.fromJson(
        jsonDecode(entRes.body) as Map<String, Object?>,
      );
      expect(snap.userId, 'sp-session-user');

      final fallbackRes = await _httpGet(
        client,
        Uri.parse('http://127.0.0.1:${server.port}/iap/entitlements-fallback'),
        headers: const {'x-fallback-token': 'ok'},
      );
      expect(fallbackRes.statusCode, 200);
      expect(
        EntitlementSnapshot.fromJson(
          jsonDecode(fallbackRes.body) as Map<String, Object?>,
        ).userId,
        'fallback-user',
      );

      // Irregular whitespace that jsonDecode->jsonEncode would change.
      const rawWebhook = '{  "event" : "charge.success" ,  "data" : { "id" : 1 } }';
      final hookRes = await _httpPost(
        client,
        Uri.parse('http://127.0.0.1:${server.port}/iap/webhooks/paystack'),
        headers: const {
          'Content-Type': 'application/json',
          'x-paystack-signature': 'sig-sp-1',
        },
        body: rawWebhook,
      );
      expect(hookRes.statusCode, 200);
      expect(utf8.decode(paystack.lastWebhookBytes!), rawWebhook);
      expect(paystack.lastWebhookSignature, 'sig-sp-1');
    });
  });

  group('ServerpodIapRepository', () {
    test('session factory closes Session even on errors while forSession does not', () async {
      final db = _InMemorySqlDb();
      var openCount = 0;
      var closeCount = 0;

      Future<_FakeSession> openSession() async {
        openCount++;
        return _FakeSession(
          database: db,
          onClose: () => closeCount++,
        );
      }

      final repo = ServerpodIapRepository(openSession);
      await repo.migrate();
      expect(openCount, 1);
      expect(closeCount, 1);
      expect(db.migratedTables, isNotEmpty);

      final throwingRepo = ServerpodIapRepository(() async {
        openCount++;
        return _FakeSession(
          database: _ThrowingDatabase(),
          onClose: () => closeCount++,
        );
      });
      await expectLater(throwingRepo.balances('u1'), throwsStateError);
      expect(openCount, 2);
      expect(closeCount, 2);

      var callerClosed = false;
      final callerSession = _FakeSession(
        database: db,
        onClose: () => callerClosed = true,
      );
      final scopedRepo = ServerpodIapRepository.forSession(callerSession);
      await scopedRepo.balances('u1');
      expect(callerClosed, isFalse);
    });

    test('executes full IapRepository contract via ServerpodDbRunner', () async {
      final db = _InMemorySqlDb();
      final repo = ServerpodIapRepository.withRunner(db);
      await repo.migrate();

      final now = DateTime.utc(2026, 12, 10, 12, 0);
      final record = PurchaseRecord(
        key: 'app_store:tx1',
        aliases: const {'app_store_orig:orig1'},
        userId: 'user-1',
        store: IapStore.appStore,
        productId: 'pro_monthly',
        storeProductId: 'ios.pro.monthly',
        type: ProductType.subscription,
        state: PurchaseState.active,
        expiresAt: now.add(const Duration(days: 30)),
        purchasedAt: now,
        autoRenewing: true,
        updatedAt: now,
      );
      await repo.upsertPurchase(record);

      final byKey = await repo.findPurchase('app_store:tx1');
      expect(byKey?.productId, 'pro_monthly');

      final byAlias = await repo.findPurchaseByAnyKey(const [
        'missing',
        'app_store_orig:orig1',
      ]);
      expect(byAlias?.key, 'app_store:tx1');

      // Updating aliases prunes stale aliases.
      await repo.upsertPurchase(
        record.copyWith(aliases: const {'app_store_orig:orig2'}),
      );
      expect(
        await repo.findPurchaseByAnyKey(const ['app_store_orig:orig1']),
        isNull,
      );
      expect(
        await repo.findPurchaseByAnyKey(const ['app_store_orig:orig2']),
        isNotNull,
      );

      final userList = await repo.purchasesForUser('user-1');
      expect(userList, hasLength(1));

      // Idempotent ledger credits & debit guard.
      final credit = LedgerEntry(
        id: 'grant:user-1:1',
        userId: 'user-1',
        currency: 'coins',
        amount: 100,
        createdAt: now,
        reason: 'purchase',
        purchaseKey: 'app_store:tx1',
      );
      expect(await repo.applyLedgerEntry(credit), isTrue);
      expect(await repo.applyLedgerEntry(credit), isFalse);
      expect((await repo.balances('user-1'))['coins'], 100);

      await expectLater(
        repo.applyLedgerEntry(
          LedgerEntry(
            id: 'spend:user-1:too-much',
            userId: 'user-1',
            currency: 'coins',
            amount: -150,
            createdAt: now,
            reason: 'spend',
          ),
        ),
        throwsA(isA<InsufficientCreditsException>()),
      );
      expect((await repo.balances('user-1'))['coins'], 100);

      expect(
        await repo.applyLedgerEntry(
          LedgerEntry(
            id: 'refund:user-1:1',
            userId: 'user-1',
            currency: 'coins',
            amount: -150,
            createdAt: now,
            reason: 'refund',
          ),
          allowNegativeBalance: true,
        ),
        isTrue,
      );
      expect((await repo.balances('user-1'))['coins'], -50);

      // Idempotent event markers.
      expect(await repo.isEventProcessed('evt-1'), isFalse);
      expect(await repo.tryMarkEventProcessed('evt-1', type: 'RENEW'), isTrue);
      expect(await repo.isEventProcessed('evt-1'), isTrue);
      expect(await repo.tryMarkEventProcessed('evt-1', type: 'RENEW'), isFalse);

      // Checkout sessions.
      final session = CheckoutSession(
        reference: 'ref-1',
        userId: 'user-1',
        productId: 'pro_monthly',
        quantity: 1,
        email: 'user@example.com',
        createdAt: now,
        amount: 5000,
        currency: 'NGN',
      );
      await repo.saveCheckoutSession(session);
      final loaded = await repo.findCheckoutSession('ref-1');
      expect(loaded?.userId, 'user-1');
      expect(loaded?.productId, 'pro_monthly');
    });
  });
}

Future<({int statusCode, String body})> _httpGet(
  HttpClient client,
  Uri uri, {
  Map<String, String> headers = const {},
}) async {
  final req = await client.getUrl(uri);
  headers.forEach(req.headers.set);
  final res = await req.close();
  return (statusCode: res.statusCode, body: await utf8.decodeStream(res));
}

Future<({int statusCode, String body})> _httpPost(
  HttpClient client,
  Uri uri, {
  Map<String, String> headers = const {},
  required String body,
}) async {
  final req = await client.postUrl(uri);
  headers.forEach(req.headers.set);
  req.add(utf8.encode(body));
  final res = await req.close();
  return (statusCode: res.statusCode, body: await utf8.decodeStream(res));
}

class _BillingEndpoint extends Endpoint with IapEndpointMixin {
  _BillingEndpoint(this.iapService);

  @override
  final IapService iapService;
}

class _FakeSession implements Session {
  _FakeSession({
    this.authenticated,
    this.database,
    this.onClose,
  });

  @override
  final AuthenticationInfo? authenticated;

  final Database? database;
  final void Function()? onClose;

  @override
  Database get db => database ?? _ThrowingDatabase();

  @override
  Future<void> close({dynamic error, StackTrace? stackTrace}) async {
    onClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingDatabase implements Database {
  @override
  Future<DatabaseResult> unsafeQuery(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
    QueryParameters? parameters,
  }) {
    throw StateError('Simulated DB failure');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingWebServer implements WebServer {
  final List<({Route route, String mountPath})> routes = [];

  @override
  void addRoute(Route route, [String path = '/']) {
    routes.add((route: route, mountPath: path));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
      key: 'app_store:orig_sp',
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
  _FakePaystackGateway(this.now);
  final DateTime now;

  Uint8List? lastWebhookBytes;
  String? lastWebhookSignature;

  @override
  IapStore get store => IapStore.paystack;

  @override
  Future<List<PaystackProductInfo>> listProducts(ProductCatalog catalog) async => [
        const PaystackProductInfo(
          productId: 'pro_monthly',
          amount: 5000,
          currency: 'NGN',
          interval: 'monthly',
          name: 'Pro Monthly',
        ),
      ];

  @override
  Future<PaystackCheckoutResponse> initializeCheckout(
    CheckoutSession session,
    ProductDefinition product, {
    String? callbackUrl,
  }) async => const PaystackCheckoutResponse(
        authorizationUrl: 'https://checkout.paystack.com/sp-1',
        accessCode: 'acc-sp-1',
        reference: 'ref-sp-1',
      );

  @override
  Future<String> manageLink(PurchaseRecord record) async =>
      'https://paystack.com/manage/${record.key}';

  @override
  Future<PurchaseRecord> cancel(PurchaseRecord record) async => record.copyWith(
        autoRenewing: false,
        updatedAt: now,
      );

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    lastWebhookBytes = request.body;
    lastWebhookSignature = request.header('x-paystack-signature');
    return const StoreNotification(eventId: 'ps-sp-1', type: 'charge.success');
  }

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

class _FakeDbResultRow extends DatabaseResultRow {
  _FakeDbResultRow(super.values);

  @override
  Map<String, dynamic> toColumnMap() => const {};
}

class _FakeDbResult extends DatabaseResult {
  _FakeDbResult(List<List<Object?>> rows)
    : super([for (final r in rows) _FakeDbResultRow(r)]);

  @override
  int get affectedRowCount => length;

  @override
  DatabaseResultSchema get schema => throw UnimplementedError();
}

/// Stateful in-memory SQL interpreter for the exact parameterized statements
/// executed by [ServerpodIapRepository] + [Database] interface.
class _InMemorySqlDb implements Database, ServerpodDbRunner, ServerpodDbSession {
  final Set<String> migratedTables = {};
  final Map<String, Map<String, Object?>> purchases = {};
  final Map<String, String> purchaseKeys = {};
  final Map<String, Map<String, Object?>> ledger = {};
  final Map<(String, String), int> balancesMap = {};
  final Map<String, String?> events = {};
  final Map<String, Map<String, Object?>> checkouts = {};

  @override
  Future<T> run<T>(Future<T> Function(ServerpodDbSession db) fn) => fn(this);

  @override
  Future<T> runTx<T>(Future<T> Function(ServerpodDbSession tx) fn) async {
    final pSnap = Map<String, Map<String, Object?>>.from(purchases);
    final kSnap = Map<String, String>.from(purchaseKeys);
    final lSnap = Map<String, Map<String, Object?>>.from(ledger);
    final bSnap = Map<(String, String), int>.from(balancesMap);
    final eSnap = Map<String, String?>.from(events);
    final cSnap = Map<String, Map<String, Object?>>.from(checkouts);
    try {
      return await fn(this);
    } catch (_) {
      purchases
        ..clear()
        ..addAll(pSnap);
      purchaseKeys
        ..clear()
        ..addAll(kSnap);
      ledger
        ..clear()
        ..addAll(lSnap);
      balancesMap
        ..clear()
        ..addAll(bSnap);
      events
        ..clear()
        ..addAll(eSnap);
      checkouts
        ..clear()
        ..addAll(cSnap);
      rethrow;
    }
  }

  @override
  Future<R> transaction<R>(
    TransactionFunction<R> transactionFunction, {
    TransactionSettings? settings,
  }) =>
      runTx((_) => transactionFunction(_DummyTx()));

  @override
  Future<DatabaseResult> unsafeQuery(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
    QueryParameters? parameters,
  }) async {
    final rows = await this.query(query);
    return _FakeDbResult(rows);
  }

  @override
  Future<int> unsafeExecute(
    String query, {
    int? timeoutInSeconds,
    Transaction? transaction,
    QueryParameters? parameters,
  }) =>
      execute(query);

  @override
  Future<int> execute(
    String sql, {
    Map<String, Object?> parameters = const {},
  }) async {
    if (sql.startsWith('CREATE TABLE') || sql.startsWith('CREATE INDEX')) {
      migratedTables.add(sql.split('\n').first.trim());
      return 0;
    }
    if (sql.contains('INTO "public"."iap_purchases"')) {
      final key = parameters['key'] as String;
      purchases[key] = {
        'user_id': parameters['user_id'],
        'updated_at': parameters['updated_at'],
        'record': parameters['record'] as String,
      };
      return 1;
    }
    if (sql.contains('DELETE FROM "public"."iap_purchase_keys"')) {
      final key = parameters['key'] as String;
      final keep = (parameters['aliases'] as List).cast<String>().toSet();
      purchaseKeys.removeWhere(
        (alias, pk) => pk == key && !keep.contains(alias),
      );
      return 1;
    }
    if (sql.contains('INTO "public"."iap_purchase_keys"')) {
      purchaseKeys[parameters['alias'] as String] = parameters['key'] as String;
      return 1;
    }
    if (sql.contains('INTO "public"."iap_balances"')) {
      final key = (
        parameters['user_id'] as String,
        parameters['currency'] as String,
      );
      balancesMap.putIfAbsent(key, () => 0);
      return 1;
    }
    if (sql.contains('UPDATE "public"."iap_balances"')) {
      final key = (
        parameters['user_id'] as String,
        parameters['currency'] as String,
      );
      balancesMap[key] = parameters['next'] as int;
      return 1;
    }
    if (sql.contains('INTO "public"."iap_checkouts"')) {
      checkouts[parameters['ref'] as String] = {
        'session': parameters['session'] as String,
      };
      return 1;
    }
    throw UnsupportedError('Unhandled execute SQL: $sql');
  }

  @override
  Future<List<List<Object?>>> query(
    String sql, {
    Map<String, Object?> parameters = const {},
  }) async {
    if (sql.contains('FROM "public"."iap_purchases" WHERE key =')) {
      final row = purchases[parameters['key'] as String];
      return row == null ? const [] : [[row['record']]];
    }
    if (sql.contains('FROM "public"."iap_purchase_keys" k')) {
      final keys = (parameters['keys'] as List).cast<String>();
      for (final k in keys) {
        final pk = purchaseKeys[k];
        if (pk != null && purchases.containsKey(pk)) {
          return [[purchases[pk]!['record']]];
        }
      }
      return const [];
    }
    if (sql.contains('FROM "public"."iap_purchases"') &&
        sql.contains('WHERE user_id =')) {
      final userId = parameters['user_id'] as String;
      final matches = purchases.values
          .where((r) => r['user_id'] == userId)
          .toList()
        ..sort(
          (a, b) => (b['updated_at'] as DateTime).compareTo(
            a['updated_at'] as DateTime,
          ),
        );
      return [for (final m in matches) [m['record']]];
    }
    if (sql.contains('INTO "public"."iap_ledger"')) {
      final id = parameters['id'] as String;
      if (ledger.containsKey(id)) return const [];
      ledger[id] = Map<String, Object?>.from(parameters);
      return [[id]];
    }
    if (sql.contains('SELECT balance FROM "public"."iap_balances"')) {
      final key = (
        parameters['user_id'] as String,
        parameters['currency'] as String,
      );
      final bal = balancesMap[key];
      return bal == null ? const [] : [[bal]];
    }
    if (sql.contains('SELECT currency, balance FROM "public"."iap_balances"')) {
      final userId = parameters['user_id'] as String?;
      return [
        for (final entry in balancesMap.entries)
          if (userId == null || entry.key.$1 == userId)
            [entry.key.$2, entry.value],
      ];
    }
    if (sql.contains('SELECT 1 FROM "public"."iap_events"')) {
      final id = parameters['id'] as String;
      return events.containsKey(id) ? const [[1]] : const [];
    }
    if (sql.contains('INTO "public"."iap_events"')) {
      final id = parameters['id'] as String;
      if (events.containsKey(id)) return const [];
      events[id] = parameters['type'] as String?;
      return [[id]];
    }
    if (sql.contains('SELECT session FROM "public"."iap_checkouts"')) {
      final row = checkouts[parameters['ref'] as String];
      return row == null ? const [] : [[row['session']]];
    }
    throw UnsupportedError('Unhandled query SQL: $sql');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DummyTx implements Transaction {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
