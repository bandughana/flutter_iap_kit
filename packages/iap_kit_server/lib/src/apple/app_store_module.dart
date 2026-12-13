import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';

import '../core/ports.dart';
import '../model/records.dart';
import 'app_store_api.dart';
import 'signed_data_verifier.dart';

/// Server-side Apple App Store integration (StoreKit 2 JWS verification,
/// App Store Server API v1, and App Store Server Notifications V2).
class AppStoreModule implements AppStoreGateway {
  AppStoreModule({
    required this.bundleId,
    this.appAppleId,
    required AppStoreServerApiKey apiKey,
    this.environments = AppStoreEnvironmentPolicy.productionWithSandboxFallback,
    List<Uint8List>? trustedRootCertificatesDer,
    bool verifyCertificateValidityDates = true,
    http.Client? httpClient,
    DateTime Function()? clock,
    Uri? productionApiBaseUrl,
    Uri? sandboxApiBaseUrl,
  }) : _clock = clock ?? DateTime.now,
       _verifier = AppStoreSignedDataVerifier(
         bundleId: bundleId,
         appAppleId: appAppleId,
         environments: environments,
         trustedRootCertificatesDer: trustedRootCertificatesDer,
         verifyValidityDates: verifyCertificateValidityDates,
         clock: clock,
       ),
       _api = AppStoreServerApiClient(
         bundleId: bundleId,
         apiKey: apiKey,
         environments: environments,
         httpClient: httpClient,
         clock: clock,
         productionBaseUrl: productionApiBaseUrl,
         sandboxBaseUrl: sandboxApiBaseUrl,
       );

  final String bundleId;
  final int? appAppleId;
  final AppStoreEnvironmentPolicy environments;
  final DateTime Function() _clock;
  final AppStoreSignedDataVerifier _verifier;
  final AppStoreServerApiClient _api;

  @override
  IapStore get store => IapStore.appStore;

  /// Exposed for diagnostics/tests.
  AppStoreServerApiClient get apiClient => _api;

  /// Exposed for diagnostics/tests.
  AppStoreSignedDataVerifier get verifier => _verifier;

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) async {
    String? transactionId;
    bool? forceSandbox;

    if (_looksLikeJws(request.verificationData)) {
      final localTx = _verifier.verifyTransaction(request.verificationData);
      transactionId = localTx['transactionId'] as String?;
      final env = localTx['environment'] as String?;
      if (env == 'Sandbox') forceSandbox = true;
      if (env == 'Production') forceSandbox = false;
    } else {
      transactionId = request.transactionId;
    }

    if (transactionId == null || transactionId.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Missing StoreKit transactionId.',
      );
    }

    return _fetchAndBuild(
      transactionId,
      context.catalog,
      forceSandbox: forceSandbox,
    );
  }

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) async {
    final txId = record.originalTransactionId ?? record.transactionId;
    if (txId == null || txId.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'PurchaseRecord has neither originalTransactionId nor transactionId.',
      );
    }
    return _fetchAndBuild(txId, catalog, forceSandbox: record.isSandbox);
  }

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    final Object? body;
    try {
      body = request.jsonBody;
    } on FormatException catch (e) {
      throw StoreException(
        IapErrorCodes.invalidSignature,
        'Malformed notification JSON: ${e.message}',
      );
    }
    if (body is! Map || body['signedPayload'] is! String) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'App Store notification missing signedPayload.',
      );
    }

    final signedPayload = body['signedPayload'] as String;
    final payload = _verifier.verifyNotification(signedPayload);
    final type = (payload['notificationType'] as String?) ?? 'UNKNOWN';
    final subtype = payload['subtype'] as String?;
    final eventId = payload['notificationUUID'] as String?;
    if (eventId == null || eventId.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Notification missing notificationUUID.',
      );
    }

    if (type == 'TEST') {
      return StoreNotification(eventId: eventId, type: type, isTest: true);
    }

    // Renewal extension summary notifications and consumption requests carry no
    // direct entitlement state change.
    if (payload.containsKey('summary') && !payload.containsKey('data')) {
      return StoreNotification(eventId: eventId, type: type);
    }
    if (type == 'CONSUMPTION_REQUEST') {
      return StoreNotification(eventId: eventId, type: type);
    }

    final data = (payload['data'] as Map?)?.cast<String, Object?>();
    if (data == null) {
      return StoreNotification(eventId: eventId, type: type);
    }

    final signedTx = data['signedTransactionInfo'] as String?;
    if (signedTx == null) {
      return StoreNotification(eventId: eventId, type: type);
    }

    final tx = _verifier.verifyTransaction(signedTx);
    final signedRenewal = data['signedRenewalInfo'] as String?;
    final renewal = signedRenewal == null
        ? null
        : _verifier.verifyRenewalInfo(signedRenewal);

    var status = (data['status'] as num?)?.toInt();
    if (status == null && tx['type'] == 'Auto-Renewable Subscription') {
      status = _inferSubscriptionStatus(type, subtype, tx, renewal);
    }

    final record = _buildRecord(
      tx: tx,
      renewal: renewal,
      subscriptionStatus: status,
      catalog: context.catalog,
      now: context.now,
    );
    return StoreNotification(
      eventId: eventId,
      type: subtype == null ? type : '$type:$subtype',
      updates: [StoreVerification(record)],
    );
  }

  Future<StoreVerification> _fetchAndBuild(
    String transactionId,
    ProductCatalog catalog, {
    bool? forceSandbox,
  }) async {
    final txResp = await _api.getTransactionInfo(
      transactionId,
      forceSandbox: forceSandbox,
    );
    final signedTx = txResp['signedTransactionInfo'] as String?;
    if (signedTx == null) {
      throw const StoreException(
        IapErrorCodes.storeUnavailable,
        'App Store response missing signedTransactionInfo.',
        retryable: true,
      );
    }

    var tx = _verifier.verifyTransaction(signedTx);
    final env = tx['environment'] as String?;
    final resolvedSandbox = forceSandbox ?? (env == 'Sandbox');

    Map<String, Object?>? renewal;
    int? status;

    if (tx['type'] == 'Auto-Renewable Subscription') {
      final originalTxId =
          (tx['originalTransactionId'] as String?) ??
          (tx['transactionId'] as String?);
      if (originalTxId != null) {
        final subResp = await _api.getAllSubscriptionStatuses(
          originalTxId,
          forceSandbox: resolvedSandbox,
        );
        final match = _findSubscriptionItem(subResp, originalTxId);
        if (match != null) {
          status = (match['status'] as num?)?.toInt();
          final latestSignedTx = match['signedTransactionInfo'] as String?;
          if (latestSignedTx != null) {
            tx = _verifier.verifyTransaction(latestSignedTx);
          }
          final signedRenewal = match['signedRenewalInfo'] as String?;
          if (signedRenewal != null) {
            renewal = _verifier.verifyRenewalInfo(signedRenewal);
          }
        }
      }
    }

    final record = _buildRecord(
      tx: tx,
      renewal: renewal,
      subscriptionStatus: status,
      catalog: catalog,
      now: _clock().toUtc(),
    );
    return StoreVerification(record);
  }

  Map<String, Object?>? _findSubscriptionItem(
    Map<String, Object?> subResp,
    String originalTransactionId,
  ) {
    final groups = subResp['data'] as List?;
    if (groups == null) return null;
    for (final group in groups) {
      if (group is! Map) continue;
      final lastTxs = group['lastTransactions'] as List?;
      if (lastTxs == null) continue;
      for (final item in lastTxs) {
        if (item is! Map) continue;
        final mapped = item.cast<String, Object?>();
        if (mapped['originalTransactionId'] == originalTransactionId) {
          return mapped;
        }
      }
    }
    return null;
  }

  PurchaseRecord _buildRecord({
    required Map<String, Object?> tx,
    required Map<String, Object?>? renewal,
    required int? subscriptionStatus,
    required ProductCatalog catalog,
    required DateTime now,
  }) {
    final storeProductId = tx['productId'] as String?;
    if (storeProductId == null) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'App Store transaction missing productId.',
      );
    }

    final product = catalog.byStoreProductId(IapStore.appStore, storeProductId);
    if (product == null) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown App Store product "$storeProductId".',
      );
    }

    final appleType = tx['type'] as String?;
    _assertMatchingProductType(appleType, product.type);

    final transactionId = tx['transactionId'] as String?;
    final originalTransactionId = tx['originalTransactionId'] as String?;
    final identity = product.type == ProductType.consumable
        ? transactionId
        : (originalTransactionId ?? transactionId);
    if (identity == null || identity.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'App Store transaction missing identifier.',
      );
    }

    final purchasedAt =
        _fromMs(tx['purchaseDate']) ??
        _fromMs(tx['originalPurchaseDate']) ??
        now;
    final expiresAt = _fromMs(tx['expiresDate']);
    final gracePeriodExpiresAt = _fromMs(renewal?['gracePeriodExpiresDate']);
    final revocationDate = _fromMs(tx['revocationDate']);
    final revocationReasonNum = (tx['revocationReason'] as num?)?.toInt();

    final PurchaseState state;
    if (revocationDate != null || subscriptionStatus == 5) {
      state = PurchaseState.revoked;
    } else if (product.type == ProductType.subscription) {
      state = _mapSubscriptionStatus(
        subscriptionStatus,
        expiresAt: expiresAt,
        now: now,
      );
    } else {
      state = PurchaseState.active;
    }

    final autoRenewStatus = (renewal?['autoRenewStatus'] as num?)?.toInt();
    final offerType = (tx['offerType'] as num?)?.toInt();
    final environment = tx['environment'] as String?;

    return PurchaseRecord(
      key: PurchaseRecord.keyFor(IapStore.appStore, identity),
      store: IapStore.appStore,
      productId: product.id,
      storeProductId: storeProductId,
      type: product.type,
      state: state,
      transactionId: transactionId,
      originalTransactionId: originalTransactionId,
      purchasedAt: purchasedAt,
      expiresAt: expiresAt,
      gracePeriodExpiresAt: state == PurchaseState.inGracePeriod
          ? gracePeriodExpiresAt
          : null,
      revokedAt: state == PurchaseState.revoked
          ? (revocationDate ?? now)
          : null,
      revocationReason: revocationReasonNum?.toString(),
      autoRenewing: autoRenewStatus == 1,
      isTrial: offerType == 1,
      isSandbox: environment == 'Sandbox',
      quantity: (tx['quantity'] as num?)?.toInt() ?? 1,
      accountToken: tx['appAccountToken'] as String?,
      storeData: {
        'environment': ?environment,
        'offer_type': ?offerType,
        if (tx['storefront'] != null) 'storefront': tx['storefront'],
        if (renewal?['autoRenewProductId'] != null)
          'auto_renew_product_id': renewal!['autoRenewProductId'],
        if (tx['inAppOwnershipType'] != null)
          'ownership_type': tx['inAppOwnershipType'],
      },
      updatedAt: now,
    );
  }

  static void _assertMatchingProductType(
    String? appleType,
    ProductType expected,
  ) {
    if (appleType == null) return;
    final matches = switch (appleType) {
      'Auto-Renewable Subscription' => expected == ProductType.subscription,
      'Non-Consumable' => expected == ProductType.nonConsumable,
      'Consumable' => expected == ProductType.consumable,
      // Non-Renewing Subscriptions are only allowed if explicitly modeled as nonConsumable.
      'Non-Renewing Subscription' => expected == ProductType.nonConsumable,
      _ => false,
    };
    if (!matches) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'App Store type "$appleType" does not match catalog type ${expected.wireName}.',
      );
    }
  }

  static PurchaseState _mapSubscriptionStatus(
    int? status, {
    required DateTime? expiresAt,
    required DateTime now,
  }) => switch (status) {
    1 => PurchaseState.active,
    2 => PurchaseState.expired,
    3 => PurchaseState.onHold,
    4 => PurchaseState.inGracePeriod,
    5 => PurchaseState.revoked,
    _ =>
      expiresAt != null && !expiresAt.isAfter(now)
          ? PurchaseState.expired
          : PurchaseState.active,
  };

  /// Infers Apple subscription status 1..5 when App Store Notification V2 does
  /// not include `data.status`.
  static int _inferSubscriptionStatus(
    String type,
    String? subtype,
    Map<String, Object?> tx,
    Map<String, Object?>? renewal,
  ) {
    if (tx['revocationDate'] != null) return 5;
    return switch (type) {
      'REFUND' || 'REVOKE' => 5,
      'EXPIRED' => 2,
      'DID_FAIL_TO_RENEW' => subtype == 'GRACE_PERIOD' ? 4 : 3,
      'GRACE_PERIOD_EXPIRED' =>
        renewal?['isInBillingRetryPeriod'] == true ? 3 : 2,
      'SUBSCRIBED' ||
      'DID_RENEW' ||
      'OFFER_REDEEMED' ||
      'REFUND_REVERSED' ||
      'DID_CHANGE_RENEWAL_STATUS' ||
      'DID_CHANGE_RENEWAL_PREF' ||
      'RENEWAL_EXTENDED' ||
      'PRICE_INCREASE' => 1,
      _ => renewal?['isInBillingRetryPeriod'] == true ? 3 : 1,
    };
  }

  static bool _looksLikeJws(String value) {
    final parts = value.split('.');
    return parts.length == 3 &&
        parts[0].isNotEmpty &&
        parts[1].isNotEmpty &&
        parts[2].isNotEmpty;
  }

  static DateTime? _fromMs(Object? raw) {
    final ms = (raw as num?)?.toInt();
    return ms == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }
}
