import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';

import '../core/ports.dart';
import '../model/records.dart';
import 'google_play_auth.dart';
import 'pubsub_auth.dart';

/// Server-side Google Play Billing verification, acknowledgment/consumption,
/// and Real-Time Developer Notifications (RTDN) handler.
class GooglePlayModule implements GooglePlayGateway {
  GooglePlayModule({
    required this.packageName,
    required this._auth,
    required this._pushAuth,
    this.useProductsV2 = true,
    DateTime Function()? clock,
    this.requestTimeout = const Duration(seconds: 15),
    Uri? apiBaseUrl,
  }) : _clock = clock ?? DateTime.now,
       _baseUrl = apiBaseUrl ?? defaultApiBaseUrl;

  static final defaultApiBaseUrl = Uri.parse(
    'https://androidpublisher.googleapis.com',
  );

  final String packageName;
  final GooglePlayAuth _auth;
  final PubSubPushAuth _pushAuth;

  /// Whether to query `purchases.productsv2.getproductpurchasev2` first for
  /// one-time products before falling back to `purchases.products.get`.
  final bool useProductsV2;
  final Duration requestTimeout;
  final DateTime Function() _clock;
  final Uri _baseUrl;

  @override
  IapStore get store => IapStore.googlePlay;

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) async {
    final token = request.verificationData;
    if (token.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Missing Google Play purchaseToken.',
      );
    }

    final product = context.catalog.byStoreProductId(
      IapStore.googlePlay,
      request.storeProductId,
    );
    if (product == null) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown Google Play product "${request.storeProductId}".',
      );
    }

    if (product.type == ProductType.subscription) {
      return _verifySubscription(
        token,
        context.catalog,
        expectedProduct: product,
      );
    }
    return _verifyProduct(
      token,
      context.catalog,
      hintedStoreProductId: request.storeProductId,
      expectedProduct: product,
    );
  }

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) async {
    final token = _tokenFromKey(record.key);
    if (record.type == ProductType.subscription) {
      return _verifySubscription(token, catalog);
    }
    return _verifyProduct(
      token,
      catalog,
      hintedStoreProductId: record.storeProductId,
    );
  }

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    await _pushAuth.verify(request);

    final Object? envelope;
    try {
      envelope = request.jsonBody;
    } on FormatException catch (e) {
      throw StoreException(
        IapErrorCodes.badRequest,
        'Malformed Pub/Sub push JSON: ${e.message}',
      );
    }
    if (envelope is! Map || envelope['message'] is! Map) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'Pub/Sub push payload missing "message" object.',
      );
    }

    final message = (envelope['message'] as Map).cast<String, Object?>();
    final messageId = message['messageId'] as String?;
    final dataB64 = message['data'] as String?;
    if (messageId == null ||
        messageId.isEmpty ||
        dataB64 == null ||
        dataB64.isEmpty) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'Pub/Sub message missing messageId or data.',
      );
    }

    final Map<String, Object?> devNotif;
    try {
      final decodedBytes = base64Decode(base64.normalize(dataB64));
      final json = jsonDecode(utf8.decode(decodedBytes));
      if (json is! Map) {
        throw const FormatException('DeveloperNotification must be a JSON object');
      }
      devNotif = json.cast<String, Object?>();
    } on FormatException catch (e) {
      throw StoreException(
        IapErrorCodes.badRequest,
        'Invalid RTDN base64 data: ${e.message}',
      );
    }

    final notifPackage = devNotif['packageName'] as String?;
    if (notifPackage != packageName) {
      throw StoreException(
        IapErrorCodes.wrongApp,
        'RTDN packageName mismatch: expected "$packageName", got "$notifPackage".',
      );
    }

    if (devNotif['testNotification'] != null) {
      return StoreNotification(
        eventId: messageId,
        type: 'TEST_NOTIFICATION',
        isTest: true,
      );
    }

    final subNotif =
        (devNotif['subscriptionNotification'] as Map?)?.cast<String, Object?>();
    if (subNotif != null) {
      final token = subNotif['purchaseToken'] as String?;
      final nType = (subNotif['notificationType'] as num?)?.toInt();
      if (token == null || token.isEmpty) {
        throw const StoreException(
          IapErrorCodes.badRequest,
          'subscriptionNotification missing purchaseToken.',
        );
      }
      final verification = await _verifySubscription(token, context.catalog);
      return StoreNotification(
        eventId: messageId,
        type: _subscriptionRtdnName(nType),
        updates: [verification],
      );
    }

    final oneTimeNotif =
        (devNotif['oneTimeProductNotification'] as Map?)
            ?.cast<String, Object?>();
    if (oneTimeNotif != null) {
      final token = oneTimeNotif['purchaseToken'] as String?;
      final sku = oneTimeNotif['sku'] as String?;
      final nType = (oneTimeNotif['notificationType'] as num?)?.toInt();
      if (token == null || token.isEmpty) {
        throw const StoreException(
          IapErrorCodes.badRequest,
          'oneTimeProductNotification missing purchaseToken.',
        );
      }
      final verification = await _verifyProduct(
        token,
        context.catalog,
        hintedStoreProductId: sku,
      );
      return StoreNotification(
        eventId: messageId,
        type: _oneTimeRtdnName(nType),
        updates: [verification],
      );
    }

    final voidedNotif =
        (devNotif['voidedPurchaseNotification'] as Map?)
            ?.cast<String, Object?>();
    if (voidedNotif != null) {
      return _handleVoidedNotification(
        messageId,
        devNotif,
        voidedNotif,
        context,
      );
    }

    return StoreNotification(eventId: messageId, type: 'UNKNOWN_RTDN');
  }

  // ---------------------------------------------------------------------------
  // Subscriptions v2
  // ---------------------------------------------------------------------------

  Future<StoreVerification> _verifySubscription(
    String token,
    ProductCatalog catalog, {
    ProductDefinition? expectedProduct,
  }) async {
    final json = await _apiGetJson(
      '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
      '/purchases/subscriptionsv2/tokens/${Uri.encodeComponent(token)}',
    );

    final respPackage = json['packageName'] as String?;
    if (respPackage != null && respPackage != packageName) {
      throw StoreException(
        IapErrorCodes.wrongApp,
        'Google Play package mismatch: $respPackage',
      );
    }

    final lineItemsRaw = json['lineItems'] as List?;
    if (lineItemsRaw == null || lineItemsRaw.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Google Play SubscriptionPurchaseV2 returned no lineItems.',
      );
    }

    ProductDefinition? product;
    Map<String, Object?>? lineItem;
    for (final raw in lineItemsRaw) {
      if (raw is! Map) continue;
      final item = raw.cast<String, Object?>();
      final itemPid = item['productId'] as String?;
      if (itemPid == null) continue;
      if (expectedProduct != null &&
          expectedProduct.googlePlayProductId != itemPid) {
        continue;
      }
      final candidate = catalog.byStoreProductId(IapStore.googlePlay, itemPid);
      if (candidate != null) {
        product = candidate;
        lineItem = item;
        break;
      }
    }

    if (product == null || lineItem == null) {
      final foundPid = (lineItemsRaw.first as Map?)?['productId'];
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown Google Play subscription product "$foundPid".',
      );
    }
    if (product.type != ProductType.subscription) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Product "${product.id}" is ${product.type.wireName}, not subscription.',
      );
    }

    final offerDetails =
        (lineItem['offerDetails'] as Map?)?.cast<String, Object?>();
    final basePlanId = offerDetails?['basePlanId'] as String?;
    if (product.googlePlayBasePlanIds.isNotEmpty &&
        (basePlanId == null ||
            !product.googlePlayBasePlanIds.contains(basePlanId))) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Base plan "$basePlanId" is not allowed for product "${product.id}".',
      );
    }

    final now = _clock().toUtc();
    final subState = json['subscriptionState'] as String?;
    final expiryTime = _parseRfc3339(lineItem['expiryTime'] as String?);
    final startTime = _parseRfc3339(json['startTime'] as String?) ?? now;
    final autoRenewPlan =
        (lineItem['autoRenewingPlan'] as Map?)?.cast<String, Object?>();
    final autoRenewEnabled =
        (autoRenewPlan?['autoRenewEnabled'] as bool?) ?? false;

    final state = _mapSubscriptionState(
      subState,
      expiryTime: expiryTime,
      now: now,
    );

    final extIds =
        (json['externalAccountIdentifiers'] as Map?)?.cast<String, Object?>();
    final accountToken = extIds?['obfuscatedExternalAccountId'] as String?;
    final linkedToken = json['linkedPurchaseToken'] as String?;
    final ackState = json['acknowledgementState'] as String?;
    final acknowledged = ackState == 'ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED';
    final storeProductId = lineItem['productId'] as String;
    final offerId = offerDetails?['offerId'] as String?;
    final offerTags =
        ((offerDetails?['offerTags'] as List?) ?? const []).cast<String>();

    // SubscriptionsV2 does not directly expose phase pricing without querying the
    // monetization catalog; treat offer tags/ids containing "trial" as trial.
    final isTrial =
        offerTags.any((t) => t.toLowerCase().contains('trial')) ||
        (offerId?.toLowerCase().contains('trial') ?? false);

    final record = PurchaseRecord(
      key: PurchaseRecord.keyFor(IapStore.googlePlay, token),
      store: IapStore.googlePlay,
      productId: product.id,
      storeProductId: storeProductId,
      type: ProductType.subscription,
      state: state,
      orderId:
          (lineItem['latestSuccessfulOrderId'] as String?) ??
          (json['latestOrderId'] as String?),
      purchasedAt: startTime,
      expiresAt: expiryTime,
      gracePeriodExpiresAt: state == PurchaseState.inGracePeriod
          ? expiryTime
          : null,
      autoRenewing:
          autoRenewEnabled &&
          (subState == 'SUBSCRIPTION_STATE_ACTIVE' ||
              subState == 'SUBSCRIPTION_STATE_IN_GRACE_PERIOD'),
      isTrial: isTrial,
      isSandbox: json['testPurchase'] != null,
      acknowledged: acknowledged,
      accountToken: accountToken,
      linkedKey: linkedToken == null || linkedToken.isEmpty
          ? null
          : PurchaseRecord.keyFor(IapStore.googlePlay, linkedToken),
      storeData: {
        'subscription_state': ?subState,
        'base_plan_id': ?basePlanId,
        'offer_id': ?offerId,
        if (json['regionCode'] != null) 'region_code': json['regionCode'],
      },
      updatedAt: now,
    );

    return StoreVerification(
      record,
      afterGrant: acknowledged
          ? null
          : (granted) async {
              await _acknowledgeSubscription(storeProductId, token);
              return granted.copyWith(acknowledged: true);
            },
    );
  }

  static PurchaseState _mapSubscriptionState(
    String? subState, {
    required DateTime? expiryTime,
    required DateTime now,
  }) => switch (subState) {
    'SUBSCRIPTION_STATE_ACTIVE' => PurchaseState.active,
    'SUBSCRIPTION_STATE_CANCELED' =>
      expiryTime != null && expiryTime.isAfter(now)
          ? PurchaseState.active
          : PurchaseState.expired,
    'SUBSCRIPTION_STATE_IN_GRACE_PERIOD' => PurchaseState.inGracePeriod,
    'SUBSCRIPTION_STATE_ON_HOLD' => PurchaseState.onHold,
    'SUBSCRIPTION_STATE_PAUSED' => PurchaseState.paused,
    'SUBSCRIPTION_STATE_PENDING' => PurchaseState.pending,
    'SUBSCRIPTION_STATE_EXPIRED' ||
    'SUBSCRIPTION_STATE_PENDING_PURCHASE_CANCELED' => PurchaseState.expired,
    _ => PurchaseState.expired,
  };

  // ---------------------------------------------------------------------------
  // One-time products (productsv2 with v1 fallback)
  // ---------------------------------------------------------------------------

  Future<StoreVerification> _verifyProduct(
    String token,
    ProductCatalog catalog, {
    String? hintedStoreProductId,
    ProductDefinition? expectedProduct,
  }) async {
    if (useProductsV2) {
      try {
        final v2 = await _apiGetJson(
          '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
          '/purchases/productsv2/tokens/${Uri.encodeComponent(token)}',
        );
        return _mapProductV2(
          v2,
          token,
          catalog,
          expectedProduct: expectedProduct,
        );
      } on StoreException catch (e) {
        // Fall back to legacy purchases.products when v2 isn't available/enabled
        // and we have a productId.
        final shouldFallback =
            !e.retryable &&
            e.code == IapErrorCodes.invalidPurchase &&
            hintedStoreProductId != null &&
            hintedStoreProductId.isNotEmpty;
        if (!shouldFallback) rethrow;
      }
    }

    final storePid =
        hintedStoreProductId ?? expectedProduct?.googlePlayProductId;
    if (storePid == null || storePid.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Missing Google Play productId for one-time purchase verification.',
      );
    }

    final v1 = await _apiGetJson(
      '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
      '/purchases/products/${Uri.encodeComponent(storePid)}'
      '/tokens/${Uri.encodeComponent(token)}',
    );
    return _mapProductV1(v1, token, storePid, catalog);
  }

  StoreVerification _mapProductV2(
    Map<String, Object?> json,
    String token,
    ProductCatalog catalog, {
    ProductDefinition? expectedProduct,
  }) {
    final lineItems = json['productLineItem'] as List?;
    if (lineItems == null || lineItems.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Google Play ProductPurchaseV2 returned no productLineItem.',
      );
    }

    ProductDefinition? product;
    Map<String, Object?>? lineItem;
    for (final raw in lineItems) {
      if (raw is! Map) continue;
      final item = raw.cast<String, Object?>();
      final pid = item['productId'] as String?;
      if (pid == null) continue;
      if (expectedProduct != null && expectedProduct.googlePlayProductId != pid) {
        continue;
      }
      final candidate = catalog.byStoreProductId(IapStore.googlePlay, pid);
      if (candidate != null) {
        product = candidate;
        lineItem = item;
        break;
      }
    }

    if (product == null || lineItem == null) {
      final pid = (lineItems.first as Map?)?['productId'];
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown Google Play one-time product "$pid".',
      );
    }
    if (product.type == ProductType.subscription) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Product "${product.id}" is a subscription, not a one-time product.',
      );
    }

    final storeProductId = lineItem['productId'] as String;
    final offerDetails =
        (lineItem['productOfferDetails'] as Map?)?.cast<String, Object?>();
    final purchaseState =
        ((json['purchaseStateContext'] as Map?)?['purchaseState'] as String?) ??
        'PURCHASE_STATE_UNSPECIFIED';
    final state = switch (purchaseState) {
      'PURCHASED' => PurchaseState.active,
      'CANCELED' || 'CANCELLED' => PurchaseState.revoked,
      'PENDING' => PurchaseState.pending,
      _ => PurchaseState.revoked,
    };

    final now = _clock().toUtc();
    final ack =
        json['acknowledgementState'] == 'ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED';
    final consumed =
        offerDetails?['consumptionState'] == 'CONSUMPTION_STATE_CONSUMED';
    final quantity = (offerDetails?['quantity'] as num?)?.toInt() ?? 1;
    final purchasedAt =
        _parseRfc3339(json['purchaseCompletionTime'] as String?) ?? now;

    final record = PurchaseRecord(
      key: PurchaseRecord.keyFor(IapStore.googlePlay, token),
      store: IapStore.googlePlay,
      productId: product.id,
      storeProductId: storeProductId,
      type: product.type,
      state: state,
      orderId: json['orderId'] as String?,
      purchasedAt: purchasedAt,
      revokedAt: state == PurchaseState.revoked ? now : null,
      isSandbox: json['testPurchaseContext'] != null,
      quantity: quantity,
      acknowledged: ack || consumed,
      consumed: consumed,
      accountToken: json['obfuscatedExternalAccountId'] as String?,
      storeData: {
        'purchase_state': purchaseState,
        if (json['regionCode'] != null) 'region_code': json['regionCode'],
      },
      updatedAt: now,
    );

    return _withOneTimePostGrant(record, product.type, storeProductId, token);
  }

  StoreVerification _mapProductV1(
    Map<String, Object?> json,
    String token,
    String storeProductId,
    ProductCatalog catalog,
  ) {
    final product = catalog.byStoreProductId(
      IapStore.googlePlay,
      storeProductId,
    );
    if (product == null) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown Google Play one-time product "$storeProductId".',
      );
    }

    final purchaseState = (json['purchaseState'] as num?)?.toInt();
    // 0: Purchased, 1: Canceled, 2: Pending
    final state = switch (purchaseState) {
      0 => PurchaseState.active,
      2 => PurchaseState.pending,
      1 || _ => PurchaseState.revoked,
    };

    final now = _clock().toUtc();
    final ack = (json['acknowledgementState'] as num?)?.toInt() == 1;
    final consumed = (json['consumptionState'] as num?)?.toInt() == 1;
    final purchaseMs = int.tryParse(
      (json['purchaseTimeMillis'] ?? '').toString(),
    );
    final purchasedAt = purchaseMs != null
        ? DateTime.fromMillisecondsSinceEpoch(purchaseMs, isUtc: true)
        : now;

    final record = PurchaseRecord(
      key: PurchaseRecord.keyFor(IapStore.googlePlay, token),
      store: IapStore.googlePlay,
      productId: product.id,
      storeProductId: storeProductId,
      type: product.type,
      state: state,
      orderId: json['orderId'] as String?,
      purchasedAt: purchasedAt,
      revokedAt: state == PurchaseState.revoked ? now : null,
      isSandbox: (json['purchaseType'] as num?)?.toInt() == 0,
      quantity: (json['quantity'] as num?)?.toInt() ?? 1,
      acknowledged: ack || consumed,
      consumed: consumed,
      accountToken: json['obfuscatedExternalAccountId'] as String?,
      storeData: {
        if (json['regionCode'] != null) 'region_code': json['regionCode'],
      },
      updatedAt: now,
    );

    return _withOneTimePostGrant(record, product.type, storeProductId, token);
  }

  StoreVerification _withOneTimePostGrant(
    PurchaseRecord record,
    ProductType type,
    String storeProductId,
    String token,
  ) {
    if (type == ProductType.consumable && !record.consumed) {
      return StoreVerification(
        record,
        afterGrant: (granted) async {
          await _consumeProduct(storeProductId, token);
          return granted.copyWith(consumed: true, acknowledged: true);
        },
      );
    }
    if (type == ProductType.nonConsumable && !record.acknowledged) {
      return StoreVerification(
        record,
        afterGrant: (granted) async {
          await _acknowledgeProduct(storeProductId, token);
          return granted.copyWith(acknowledged: true);
        },
      );
    }
    return StoreVerification(record);
  }

  // ---------------------------------------------------------------------------
  // Voided purchases RTDN
  // ---------------------------------------------------------------------------

  Future<StoreNotification> _handleVoidedNotification(
    String messageId,
    Map<String, Object?> devNotif,
    Map<String, Object?> voided,
    NotificationContext context,
  ) async {
    final token = voided['purchaseToken'] as String?;
    if (token == null || token.isEmpty) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'voidedPurchaseNotification missing purchaseToken.',
      );
    }
    final productType = (voided['productType'] as num?)?.toInt();
    final refundType = (voided['refundType'] as num?)?.toInt();
    final key = PurchaseRecord.keyFor(IapStore.googlePlay, token);
    final eventMs = int.tryParse((devNotif['eventTimeMillis'] ?? '').toString());
    final eventTime = eventMs != null
        ? DateTime.fromMillisecondsSinceEpoch(eventMs, isUtc: true)
        : context.now;

    PurchaseRecord? base = await context.repository.findPurchase(key);
    if (base == null) {
      if (productType == 1) {
        base = (await _verifySubscription(token, context.catalog)).record;
      } else if (productType == 2 && useProductsV2) {
        base = (await _verifyProduct(token, context.catalog)).record;
      }
    }

    if (base == null) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Cannot resolve voided purchase "$key" without an existing record.',
      );
    }

    final revoked = base.copyWith(
      state: PurchaseState.revoked,
      revokedAt: eventTime,
      revocationReason: refundType == 2 ? 'partial_refund' : 'full_refund',
      autoRenewing: false,
      updatedAt: context.now,
    );
    return StoreNotification(
      eventId: messageId,
      type: 'VOIDED_PURCHASE',
      updates: [StoreVerification(revoked)],
    );
  }

  // ---------------------------------------------------------------------------
  // HTTP helpers
  // ---------------------------------------------------------------------------

  Future<void> _acknowledgeSubscription(String subscriptionId, String token) =>
      _apiPostEmpty(
        '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
        '/purchases/subscriptions/${Uri.encodeComponent(subscriptionId)}'
        '/tokens/${Uri.encodeComponent(token)}:acknowledge',
      );

  Future<void> _acknowledgeProduct(String productId, String token) =>
      _apiPostEmpty(
        '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
        '/purchases/products/${Uri.encodeComponent(productId)}'
        '/tokens/${Uri.encodeComponent(token)}:acknowledge',
      );

  Future<void> _consumeProduct(String productId, String token) => _apiPostEmpty(
    '/androidpublisher/v3/applications/${Uri.encodeComponent(packageName)}'
    '/purchases/products/${Uri.encodeComponent(productId)}'
    '/tokens/${Uri.encodeComponent(token)}:consume',
  );

  Future<Map<String, Object?>> _apiGetJson(String path) async {
    final client = await _client();
    final uri = _baseUrl.replace(path: path);
    final http.Response res;
    try {
      res = await client
          .get(uri, headers: {'Accept': 'application/json'})
          .timeout(requestTimeout);
    } on TimeoutException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API timed out: $e',
        retryable: true,
      );
    } on SocketException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API network error: $e',
        retryable: true,
      );
    } on http.ClientException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API HTTP error: $e',
        retryable: true,
      );
    }

    if (res.statusCode == 200) {
      final decoded = jsonDecode(res.body);
      if (decoded is! Map) {
        throw const StoreException(
          IapErrorCodes.storeUnavailable,
          'Non-object response from Google Play API.',
          retryable: true,
        );
      }
      return decoded.cast<String, Object?>();
    }

    _throwHttpError(res);
  }

  Future<void> _apiPostEmpty(String path) async {
    final client = await _client();
    final uri = _baseUrl.replace(path: path);
    final http.Response res;
    try {
      res = await client
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: '{}',
          )
          .timeout(requestTimeout);
    } on TimeoutException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API POST timed out: $e',
        retryable: true,
      );
    } on SocketException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API POST network error: $e',
        retryable: true,
      );
    } on http.ClientException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Google Play API POST HTTP error: $e',
        retryable: true,
      );
    }

    if (res.statusCode >= 200 && res.statusCode < 300) return;
    _throwHttpError(res);
  }

  Future<http.Client> _client() async {
    try {
      return await _auth.client();
    } catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Failed obtaining Google Play OAuth credentials: $e',
        retryable: true,
      );
    }
  }

  Never _throwHttpError(http.Response res) {
    if (res.statusCode == 400 ||
        res.statusCode == 404 ||
        res.statusCode == 410) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Google Play rejected token (HTTP ${res.statusCode}): ${res.body}',
      );
    }
    // 401/403 (auth misconfiguration) and 429/5xx are marked retryable so
    // the client does not finish/discard an unacknowledged transaction while
    // server credentials or Play APIs recover.
    throw StoreException(
      IapErrorCodes.storeUnavailable,
      'Google Play API HTTP ${res.statusCode}: ${res.body}',
      retryable: true,
    );
  }

  static String _tokenFromKey(String key) {
    const prefix = 'google_play:';
    return key.startsWith(prefix) ? key.substring(prefix.length) : key;
  }

  static DateTime? _parseRfc3339(String? raw) =>
      raw == null || raw.isEmpty ? null : DateTime.parse(raw).toUtc();

  static String _subscriptionRtdnName(int? type) => switch (type) {
    1 => 'SUBSCRIPTION_RECOVERED',
    2 => 'SUBSCRIPTION_RENEWED',
    3 => 'SUBSCRIPTION_CANCELED',
    4 => 'SUBSCRIPTION_PURCHASED',
    5 => 'SUBSCRIPTION_ON_HOLD',
    6 => 'SUBSCRIPTION_IN_GRACE_PERIOD',
    7 => 'SUBSCRIPTION_RESTARTED',
    8 => 'SUBSCRIPTION_PRICE_CHANGE_CONFIRMED',
    9 => 'SUBSCRIPTION_DEFERRED',
    10 => 'SUBSCRIPTION_PAUSED',
    11 => 'SUBSCRIPTION_PAUSE_SCHEDULE_CHANGED',
    12 => 'SUBSCRIPTION_REVOKED',
    13 => 'SUBSCRIPTION_EXPIRED',
    20 => 'SUBSCRIPTION_PENDING_PURCHASE_CANCELED',
    _ => 'SUBSCRIPTION_UNKNOWN_${type ?? 'null'}',
  };

  static String _oneTimeRtdnName(int? type) => switch (type) {
    1 => 'ONE_TIME_PRODUCT_PURCHASED',
    2 => 'ONE_TIME_PRODUCT_CANCELED',
    _ => 'ONE_TIME_PRODUCT_UNKNOWN_${type ?? 'null'}',
  };
}
