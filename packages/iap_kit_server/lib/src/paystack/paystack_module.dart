import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';

import '../core/ports.dart';
import '../model/records.dart';

/// Server-side Paystack integration for web and desktop purchases and
/// subscriptions.
///
/// Notes:
/// * `email_token` returned by Paystack for subscriptions is stored in
///   [PurchaseRecord.storeData] because `POST /subscription/disable` requires
///   it. Treat purchase records as server-internal (never expose `storeData`
///   to untrusted clients).
/// * When [verifySourceIp] is enabled, [parseNotification] inspects
///   `x-forwarded-for` (first hop) / `x-real-ip`. Only enable this when your
///   reverse proxy strips or overwrites client-supplied forwarding headers.
class PaystackModule implements PaystackGateway {
  PaystackModule({
    required this._secretKey,
    this.defaultCallbackUrl,
    this.channels,
    String? subaccount,
    String? splitCode,
    this.transactionCharge,
    String? bearer,
    this.failedPaymentGracePeriod = const Duration(days: 3),
    this.verifySourceIp = false,
    Set<String>? webhookIps,
    this.planCacheTtl = const Duration(minutes: 5),
    this.requestTimeout = const Duration(seconds: 15),
    http.Client? httpClient,
    DateTime Function()? clock,
    Uri? baseUrl,
  }) : subaccount = _normalizeOptional(subaccount),
       splitCode = _normalizeOptional(splitCode),
       bearer = _normalizeOptional(bearer),
       webhookIps = Set.unmodifiable(webhookIps ?? defaultWebhookIps),
       _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null,
       _clock = clock ?? DateTime.now,
       _baseUrl = baseUrl ?? defaultBaseUrl {
    if (_secretKey.isEmpty) {
      throw ArgumentError('Paystack secretKey must not be empty.');
    }
    if (this.subaccount != null && this.splitCode != null) {
      throw ArgumentError(
        'Paystack subaccount and splitCode cannot both be set.',
      );
    }
    if (transactionCharge != null && transactionCharge! < 0) {
      throw ArgumentError.value(
        transactionCharge,
        'transactionCharge',
        'Must be non-negative.',
      );
    }
    if (this.bearer != null &&
        this.bearer != 'account' &&
        this.bearer != 'subaccount') {
      throw ArgumentError.value(
        this.bearer,
        'bearer',
        'Must be "account" or "subaccount".',
      );
    }
  }

  static final defaultBaseUrl = Uri.parse('https://api.paystack.co');

  /// Paystack's documented webhook egress IPv4 addresses.
  static const defaultWebhookIps = {
    '52.31.139.75',
    '52.49.173.169',
    '52.214.14.220',
  };

  final String _secretKey;
  final String? defaultCallbackUrl;
  final List<String>? channels;
  final String? subaccount;
  final String? splitCode;
  final int? transactionCharge;
  final String? bearer;
  final Duration failedPaymentGracePeriod;
  final bool verifySourceIp;
  final Set<String> webhookIps;
  final Duration planCacheTtl;
  final Duration requestTimeout;

  final http.Client _http;
  final bool _ownsHttp;
  final DateTime Function() _clock;
  final Uri _baseUrl;

  final Map<String, _CachedPlan> _planCache = {};

  @override
  IapStore get store => IapStore.paystack;

  // ---------------------------------------------------------------------------
  // Checkout, catalog, manage & cancel
  // ---------------------------------------------------------------------------

  @override
  Future<PaystackCheckoutResponse> initializeCheckout(
    CheckoutSession session,
    ProductDefinition product, {
    String? callbackUrl,
  }) async {
    int? amount = session.amount;
    String? currency = session.currency;

    if (session.planCode != null) {
      final plan = await _fetchPlan(session.planCode!);
      amount = plan.amount;
      currency = plan.currency;
    }

    if (amount == null || amount <= 0) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'Missing Paystack amount for product checkout.',
      );
    }

    final cfg = product.paystack;
    final productSubaccount = _normalizeOptional(cfg?.subaccount);
    final productSplitCode = _normalizeOptional(cfg?.splitCode);
    if (productSubaccount != null && productSplitCode != null) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'Paystack product cannot specify both subaccount and splitCode.',
      );
    }

    final String? resolvedSubaccount;
    final String? resolvedSplitCode;
    if (productSubaccount != null) {
      resolvedSubaccount = productSubaccount;
      resolvedSplitCode = null;
    } else if (productSplitCode != null) {
      resolvedSubaccount = null;
      resolvedSplitCode = productSplitCode;
    } else {
      resolvedSubaccount = subaccount;
      resolvedSplitCode = splitCode;
    }

    final resolvedTransactionCharge = resolvedSubaccount != null
        ? (cfg?.transactionCharge ?? transactionCharge)
        : null;
    final resolvedBearer = resolvedSubaccount != null
        ? (_normalizeOptional(cfg?.bearer) ?? bearer)
        : null;

    final resolvedCallback = callbackUrl ?? defaultCallbackUrl;
    final body = <String, Object?>{
      'email': session.email,
      'reference': session.reference,
      'amount': amount.toString(),
      'currency': ?currency,
      if (session.planCode != null) 'plan': session.planCode,
      'callback_url': ?resolvedCallback,
      'channels': ?channels,
      'subaccount': ?resolvedSubaccount,
      'split_code': ?resolvedSplitCode,
      'transaction_charge': ?resolvedTransactionCharge,
      'bearer': ?resolvedBearer,
      'metadata': {
        'iap_kit': {
          'user_id': session.userId,
          'product_id': session.productId,
          'quantity': session.quantity,
          'reference': session.reference,
        },
      },
    };

    final data = await _apiJson('POST', '/transaction/initialize', body: body);
    return PaystackCheckoutResponse(
      authorizationUrl: data['authorization_url'] as String,
      accessCode: data['access_code'] as String,
      reference: (data['reference'] as String?) ?? session.reference,
    );
  }

  @override
  Future<List<PaystackProductInfo>> listProducts(ProductCatalog catalog) async {
    final out = <PaystackProductInfo>[];
    for (final product in catalog.forStore(IapStore.paystack)) {
      final cfg = product.paystack!;
      if (cfg.planCode != null) {
        final plan = await _fetchPlan(cfg.planCode!);
        out.add(
          PaystackProductInfo(
            productId: product.id,
            amount: plan.amount,
            currency: plan.currency,
            interval: plan.interval,
            name: plan.name ?? product.title,
          ),
        );
      } else {
        out.add(
          PaystackProductInfo(
            productId: product.id,
            amount: cfg.amount!,
            currency: cfg.currency!,
            name: product.title,
          ),
        );
      }
    }
    return out;
  }

  @override
  Future<String> manageLink(PurchaseRecord record) async {
    final code = record.storeData['subscription_code'] as String?;
    if (code == null || code.isEmpty) {
      throw const IapApiError(
        IapErrorCodes.notFound,
        'Paystack subscription_code is not yet available for this record.',
        statusCode: 404,
      );
    }
    final data = await _apiJson(
      'GET',
      '/subscription/${Uri.encodeComponent(code)}/manage/link',
    );
    final link = data['link'] as String?;
    if (link == null || link.isEmpty) {
      throw const StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack manage link missing from response.',
        retryable: true,
      );
    }
    return link;
  }

  @override
  Future<PurchaseRecord> cancel(PurchaseRecord record) async {
    final code = record.storeData['subscription_code'] as String?;
    final emailToken = record.storeData['email_token'] as String?;
    if (code == null ||
        code.isEmpty ||
        emailToken == null ||
        emailToken.isEmpty) {
      throw const IapApiError(
        IapErrorCodes.notFound,
        'Missing Paystack subscription_code or email_token to cancel.',
        statusCode: 404,
      );
    }
    await _rawRequest(
      'POST',
      '/subscription/disable',
      body: {'code': code, 'token': emailToken},
    );
    return (await _fetchAndBuildSubscription(
      code,
      productId: record.productId,
      fallbackKey: record.key,
      userId: record.userId,
    )).record;
  }

  // ---------------------------------------------------------------------------
  // Verify & refresh
  // ---------------------------------------------------------------------------

  @override
  Future<StoreVerification> verify(
    VerifyPurchaseRequest request,
    VerificationContext context,
  ) async {
    final reference = request.verificationData;
    if (reference.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Missing Paystack transaction reference.',
      );
    }

    final session = await context.repository.findCheckoutSession(reference);
    if (session == null) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Unknown Paystack checkout reference "$reference".',
      );
    }

    final product = context.catalog.byId(session.productId);
    if (product == null || product.paystack == null) {
      throw StoreException(
        IapErrorCodes.unknownProduct,
        'Unknown Paystack product "${session.productId}".',
      );
    }

    final tx = await _apiJson(
      'GET',
      '/transaction/verify/${Uri.encodeComponent(reference)}',
    );

    if (tx['reference'] != reference) {
      throw const StoreException(
        IapErrorCodes.invalidPurchase,
        'Paystack transaction reference mismatch.',
      );
    }

    final status = (tx['status'] as String?)?.toLowerCase();
    final now = _clock().toUtc();
    if (_isPendingStatus(status)) {
      return StoreVerification(
        PurchaseRecord(
          key: PurchaseRecord.keyFor(IapStore.paystack, reference),
          userId: session.userId,
          store: IapStore.paystack,
          productId: product.id,
          storeProductId: product.id,
          type: product.type,
          state: PurchaseState.pending,
          transactionId: tx['id']?.toString(),
          orderId: reference,
          purchasedAt: now,
          isSandbox: tx['domain'] == 'test',
          quantity: session.quantity,
          updatedAt: now,
        ),
      );
    }

    if (status == 'reversed') {
      return StoreVerification(
        PurchaseRecord(
          key: PurchaseRecord.keyFor(IapStore.paystack, reference),
          userId: session.userId,
          store: IapStore.paystack,
          productId: product.id,
          storeProductId: product.id,
          type: product.type,
          state: PurchaseState.revoked,
          transactionId: tx['id']?.toString(),
          orderId: reference,
          purchasedAt: now,
          revokedAt: now,
          revocationReason: 'reversed',
          isSandbox: tx['domain'] == 'test',
          quantity: session.quantity,
          updatedAt: now,
        ),
      );
    }

    if (status != 'success') {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Paystack transaction "$reference" has status "$status".',
      );
    }

    final metaIap = _extractIapMetadata(tx);
    if (metaIap != null) {
      if (metaIap['reference'] != null && metaIap['reference'] != reference) {
        throw const StoreException(
          IapErrorCodes.invalidPurchase,
          'Paystack metadata reference mismatch.',
        );
      }
      if (metaIap['user_id'] != null &&
          metaIap['user_id'] != session.userId) {
        throw const StoreException(
          IapErrorCodes.accountMismatch,
          'Paystack metadata user mismatch.',
        );
      }
    }

    if (product.type == ProductType.subscription) {
      final expectedPlan = session.planCode!;
      final txPlanCode = _extractPlanCode(tx);
      if (txPlanCode != null && txPlanCode != expectedPlan) {
        throw StoreException(
          IapErrorCodes.invalidPurchase,
          'Paystack plan mismatch: expected "$expectedPlan", got "$txPlanCode".',
        );
      }
      return _buildSubscriptionVerificationFromTx(
        tx: tx,
        reference: reference,
        product: product,
        planCode: expectedPlan,
        userId: session.userId,
        now: now,
      );
    }

    // One-time payment checks
    final paidAmount = (tx['amount'] as num?)?.toInt() ?? 0;
    final paidCurrency = (tx['currency'] as String?)?.toUpperCase();
    if (session.amount != null && paidAmount < session.amount!) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Paystack underpaid: expected ${session.amount}, got $paidAmount.',
      );
    }
    if (session.currency != null &&
        paidCurrency != session.currency!.toUpperCase()) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Paystack currency mismatch: expected ${session.currency}, got $paidCurrency.',
      );
    }

    final paidAt = _parseDate(tx['paid_at'] ?? tx['created_at']) ?? now;
    final customerCode = _extractCustomerCode(tx);
    final subaccountCode = _extractSubaccountCode(tx);
    return StoreVerification(
      PurchaseRecord(
        key: PurchaseRecord.keyFor(IapStore.paystack, reference),
        userId: session.userId,
        store: IapStore.paystack,
        productId: product.id,
        storeProductId: product.id,
        type: product.type,
        state: PurchaseState.active,
        transactionId: tx['id']?.toString(),
        orderId: reference,
        purchasedAt: paidAt,
        isSandbox: tx['domain'] == 'test',
        quantity: session.quantity,
        storeData: {
          'customer_code': ?customerCode,
          'currency': ?paidCurrency,
          'subaccount_code': ?subaccountCode,
        },
        updatedAt: now,
      ),
    );
  }

  @override
  Future<StoreVerification> refresh(
    PurchaseRecord record,
    ProductCatalog catalog,
  ) async {
    final subCode = record.storeData['subscription_code'] as String?;
    if (record.type == ProductType.subscription &&
        subCode != null &&
        subCode.isNotEmpty) {
      return _fetchAndBuildSubscription(
        subCode,
        productId: record.productId,
        fallbackKey: record.key,
        userId: record.userId,
      );
    }

    final reference = record.orderId ?? _refFromKey(record.key);
    final tx = await _apiJson(
      'GET',
      '/transaction/verify/${Uri.encodeComponent(reference)}',
    );
    final status = (tx['status'] as String?)?.toLowerCase();
    final now = _clock().toUtc();
    final state = switch (status) {
      'success' => PurchaseState.active,
      'reversed' => PurchaseState.revoked,
      _ when _isPendingStatus(status) => PurchaseState.pending,
      _ => PurchaseState.expired,
    };
    return StoreVerification(
      record.copyWith(
        state: state,
        revokedAt: state == PurchaseState.revoked ? now : null,
        updatedAt: now,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Webhooks
  // ---------------------------------------------------------------------------

  @override
  Future<StoreNotification> parseNotification(
    IapHttpRequest request,
    NotificationContext context,
  ) async {
    if (verifySourceIp) {
      final ip = _extractClientIp(request);
      if (ip == null || !webhookIps.contains(ip)) {
        throw StoreException(
          IapErrorCodes.invalidSignature,
          'Paystack webhook IP "$ip" not in allow-list.',
        );
      }
    }

    final signature = request.header('x-paystack-signature');
    if (signature == null || signature.isEmpty) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Missing x-paystack-signature header.',
      );
    }
    final expectedSig = _hmacSha512Hex(request.body, _secretKey);
    if (!_constantTimeEquals(signature.toLowerCase(), expectedSig)) {
      throw const StoreException(
        IapErrorCodes.invalidSignature,
        'Invalid Paystack webhook HMAC-SHA512 signature.',
      );
    }

    final Object? decoded;
    try {
      decoded = request.jsonBody;
    } on FormatException catch (e) {
      throw StoreException(
        IapErrorCodes.badRequest,
        'Malformed Paystack webhook JSON: ${e.message}',
      );
    }
    if (decoded is! Map) {
      throw const StoreException(
        IapErrorCodes.badRequest,
        'Paystack webhook body must be a JSON object.',
      );
    }

    final event = decoded['event'] as String? ?? 'unknown';
    final data =
        (decoded['data'] as Map?)?.cast<String, Object?>() ?? const {};
    final eventId = _deriveEventId(event, data, request.body);

    switch (event) {
      case 'charge.success':
        final update = await _handleChargeSuccess(data, context);
        return StoreNotification(
          eventId: eventId,
          type: event,
          updates: update == null ? const [] : [update],
        );

      case 'subscription.create':
      case 'subscription.not_renew':
      case 'subscription.disable':
      case 'invoice.update':
      case 'invoice.payment_failed':
        final update = await _handleSubscriptionEvent(data, context);
        return StoreNotification(
          eventId: eventId,
          type: event,
          updates: update == null ? const [] : [update],
        );

      case 'refund.processed':
        final update = await _handleRefundProcessed(data, context);
        return StoreNotification(
          eventId: eventId,
          type: event,
          updates: update == null ? const [] : [update],
        );

      default:
        return StoreNotification(eventId: eventId, type: event);
    }
  }

  Future<StoreVerification?> _handleChargeSuccess(
    Map<String, Object?> data,
    NotificationContext context,
  ) async {
    final reference = data['reference'] as String?;
    if (reference == null || reference.isEmpty) return null;

    final txPlanCode = _extractPlanCode(data);
    final customerCode = _extractCustomerCode(data);

    // Renewal or initial subscription charge.
    if (txPlanCode != null && txPlanCode.isNotEmpty) {
      final product = context.catalog.byPaystackPlanCode(txPlanCode);
      if (product == null) return null;

      final lookupKeys = <String>[
        PurchaseRecord.keyFor(IapStore.paystack, reference),
        if (customerCode != null)
          _customerPlanAlias(customerCode, txPlanCode),
      ];
      final existing = await context.repository.findPurchaseByAnyKey(lookupKeys);
      final metaIap = _extractIapMetadata(data);
      final userId = existing?.userId ?? (metaIap?['user_id'] as String?);

      return _buildSubscriptionVerificationFromTx(
        tx: data,
        reference: existing?.orderId ?? reference,
        product: product,
        planCode: txPlanCode,
        userId: userId,
        now: context.now,
        existingKey: existing?.key,
      );
    }

    // One-time payment webhook.
    final session = await context.repository.findCheckoutSession(reference);
    final metaIap = _extractIapMetadata(data);
    final productId =
        session?.productId ?? (metaIap?['product_id'] as String?);
    final userId = session?.userId ?? (metaIap?['user_id'] as String?);
    if (productId == null) return null;
    final product = context.catalog.byId(productId);
    if (product == null || product.paystack == null) return null;

    // Re-verify against Paystack API rather than trusting webhook fields alone.
    final verifiedTx = await _apiJson(
      'GET',
      '/transaction/verify/${Uri.encodeComponent(reference)}',
    );
    if ((verifiedTx['status'] as String?)?.toLowerCase() != 'success') {
      return null;
    }

    final quantity =
        session?.quantity ?? (metaIap?['quantity'] as num?)?.toInt() ?? 1;
    final paidAmount = (verifiedTx['amount'] as num?)?.toInt() ?? 0;
    final expectedMinAmount =
        session?.amount ??
        (product.paystack!.amount == null
            ? null
            : product.paystack!.amount! * quantity);
    if (expectedMinAmount != null && paidAmount < expectedMinAmount) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        'Paystack webhook underpaid: expected $expectedMinAmount, got $paidAmount.',
      );
    }

    final paidAt =
        _parseDate(verifiedTx['paid_at'] ?? verifiedTx['created_at']) ??
        context.now;
    return StoreVerification(
      PurchaseRecord(
        key: PurchaseRecord.keyFor(IapStore.paystack, reference),
        userId: userId,
        store: IapStore.paystack,
        productId: product.id,
        storeProductId: product.id,
        type: product.type,
        state: PurchaseState.active,
        transactionId: verifiedTx['id']?.toString(),
        orderId: reference,
        purchasedAt: paidAt,
        isSandbox: verifiedTx['domain'] == 'test',
        quantity: quantity,
        storeData: {
          'customer_code': ?_extractCustomerCode(verifiedTx),
          if (verifiedTx['currency'] != null)
            'currency': verifiedTx['currency'],
          'subaccount_code': ?_extractSubaccountCode(verifiedTx),
        },
        updatedAt: context.now,
      ),
    );
  }

  Future<StoreVerification?> _handleSubscriptionEvent(
    Map<String, Object?> data,
    NotificationContext context,
  ) async {
    final subCode =
        (data['subscription_code'] as String?) ??
        ((data['subscription'] as Map?)?['subscription_code'] as String?);
    if (subCode == null || subCode.isEmpty) return null;

    final planCode = _extractPlanCode(data);
    final product = planCode == null
        ? null
        : context.catalog.byPaystackPlanCode(planCode);
    final customerCode = _extractCustomerCode(data);
    final existing = await context.repository.findPurchaseByAnyKey([
      _subAlias(subCode),
      if (customerCode != null && planCode != null)
        _customerPlanAlias(customerCode, planCode),
    ]);

    final resolvedProduct =
        product ??
        (existing == null ? null : context.catalog.byId(existing.productId));
    if (resolvedProduct == null) return null;

    return _fetchAndBuildSubscription(
      subCode,
      productId: resolvedProduct.id,
      fallbackKey: existing?.key ?? _subAlias(subCode),
      userId: existing?.userId,
    );
  }

  Future<StoreVerification?> _handleRefundProcessed(
    Map<String, Object?> data,
    NotificationContext context,
  ) async {
    final txRef =
        (data['transaction_reference'] as String?) ??
        ((data['transaction'] as Map?)?['reference'] as String?);
    if (txRef == null || txRef.isEmpty) return null;

    final key = PurchaseRecord.keyFor(IapStore.paystack, txRef);
    var existing = await context.repository.findPurchaseByAnyKey([key]);

    if (existing == null) {
      // Try verifying the transaction to discover customer/plan subscription alias.
      try {
        final tx = await _apiJson(
          'GET',
          '/transaction/verify/${Uri.encodeComponent(txRef)}',
        );
        final customerCode = _extractCustomerCode(tx);
        final planCode = _extractPlanCode(tx);
        if (customerCode != null && planCode != null) {
          existing = await context.repository.findPurchaseByAnyKey([
            _customerPlanAlias(customerCode, planCode),
          ]);
        }
      } catch (_) {}
    }

    if (existing == null) return null;
    final now = context.now;
    return StoreVerification(
      existing.copyWith(
        state: PurchaseState.revoked,
        revokedAt: now,
        revocationReason: 'refund.processed',
        autoRenewing: false,
        updatedAt: now,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Subscription mapping & HTTP helpers
  // ---------------------------------------------------------------------------

  Future<StoreVerification> _buildSubscriptionVerificationFromTx({
    required Map<String, Object?> tx,
    required String reference,
    required ProductDefinition product,
    required String planCode,
    required String? userId,
    required DateTime now,
    String? existingKey,
  }) async {
    final customerCode = _extractCustomerCode(tx);
    final customerId = (tx['customer'] as Map?)?['id'];
    final plan = await _fetchPlan(planCode);
    final planId = (tx['plan_object'] as Map?)?['id'] ?? plan.id;

    Map<String, Object?>? subData;
    if (customerId != null && planId != null) {
      try {
        final list = await _apiGetList(
          '/subscription',
          query: {'customer': '$customerId', 'plan': '$planId'},
        );
        if (list.isNotEmpty) {
          subData = list.first;
        }
      } on StoreException catch (e) {
        if (e.retryable) rethrow;
      }
    }

    final paidAt = _parseDate(tx['paid_at'] ?? tx['created_at']) ?? now;
    final recordKey =
        existingKey ?? PurchaseRecord.keyFor(IapStore.paystack, reference);
    final aliases = <String>{
      if (customerCode != null) _customerPlanAlias(customerCode, planCode),
    };

    if (subData != null) {
      final subCode = subData['subscription_code'] as String?;
      if (subCode != null) aliases.add(_subAlias(subCode));
      final record = _mapSubscriptionRecord(
        subData,
        key: recordKey,
        aliases: aliases,
        productId: product.id,
        planCode: planCode,
        userId: userId,
        orderId: reference,
        purchasedAtFallback: paidAt,
        isSandboxFallback: tx['domain'] == 'test',
        now: now,
      );
      return StoreVerification(record);
    }

    // Paystack creates the subscription asynchronously right after charge.success;
    // estimate expiry from plan interval until subscription.create arrives.
    return StoreVerification(
      PurchaseRecord(
        key: recordKey,
        aliases: aliases,
        userId: userId,
        store: IapStore.paystack,
        productId: product.id,
        storeProductId: product.id,
        type: ProductType.subscription,
        state: PurchaseState.active,
        transactionId: tx['id']?.toString(),
        orderId: reference,
        purchasedAt: paidAt,
        expiresAt: _addInterval(paidAt, plan.interval),
        autoRenewing: true,
        isSandbox: tx['domain'] == 'test',
        storeData: {
          'plan_code': planCode,
          'customer_code': ?customerCode,
          'subaccount_code': ?_extractSubaccountCode(tx),
        },
        updatedAt: now,
      ),
    );
  }

  Future<StoreVerification> _fetchAndBuildSubscription(
    String subscriptionCode, {
    required String productId,
    required String fallbackKey,
    required String? userId,
  }) async {
    final sub = await _apiJson(
      'GET',
      '/subscription/${Uri.encodeComponent(subscriptionCode)}',
    );
    final planCode = _extractPlanCode(sub) ?? '';
    final customerCode = _extractCustomerCode(sub);
    final now = _clock().toUtc();
    return StoreVerification(
      _mapSubscriptionRecord(
        sub,
        key: fallbackKey,
        aliases: {
          _subAlias(subscriptionCode),
          if (customerCode != null && planCode.isNotEmpty)
            _customerPlanAlias(customerCode, planCode),
        },
        productId: productId,
        planCode: planCode,
        userId: userId,
        purchasedAtFallback: now,
        isSandboxFallback: sub['domain'] == 'test',
        now: now,
      ),
    );
  }

  PurchaseRecord _mapSubscriptionRecord(
    Map<String, Object?> sub, {
    required String key,
    required Set<String> aliases,
    required String productId,
    required String planCode,
    required String? userId,
    String? orderId,
    required DateTime purchasedAtFallback,
    required bool isSandboxFallback,
    required DateTime now,
  }) {
    final subStatus = (sub['status'] as String?)?.toLowerCase();
    final subCode = sub['subscription_code'] as String?;
    final emailToken = sub['email_token'] as String?;
    final customerCode = _extractCustomerCode(sub);
    final nextPayment = _parseDate(sub['next_payment_date']);
    final mostRecentInvoice =
        (sub['most_recent_invoice'] as Map?)?.cast<String, Object?>();
    final invoiceDate = _parseDate(
      mostRecentInvoice?['period_end'] ?? mostRecentInvoice?['created_at'],
    );
    final createdAt = _parseDate(sub['createdAt']) ?? purchasedAtFallback;

    late final PurchaseState state;
    late final bool autoRenewing;
    DateTime? graceEnd;

    switch (subStatus) {
      case 'active':
        state = PurchaseState.active;
        autoRenewing = true;
      case 'non-renewing':
        state = PurchaseState.active;
        autoRenewing = false;
      case 'attention':
        final base = nextPayment ?? invoiceDate ?? now;
        graceEnd = base.add(failedPaymentGracePeriod);
        if (now.isBefore(graceEnd)) {
          state = PurchaseState.inGracePeriod;
        } else {
          state = PurchaseState.onHold;
        }
        autoRenewing = true;
      case 'cancelled':
        if (nextPayment != null && nextPayment.isAfter(now)) {
          state = PurchaseState.active;
        } else {
          state = PurchaseState.expired;
        }
        autoRenewing = false;
      case 'completed':
      default:
        state = PurchaseState.expired;
        autoRenewing = false;
    }

    return PurchaseRecord(
      key: key,
      aliases: aliases,
      userId: userId,
      store: IapStore.paystack,
      productId: productId,
      storeProductId: productId,
      type: ProductType.subscription,
      state: state,
      orderId: orderId,
      purchasedAt: createdAt,
      expiresAt: nextPayment ?? invoiceDate,
      gracePeriodExpiresAt: state == PurchaseState.inGracePeriod
          ? graceEnd
          : null,
      autoRenewing: autoRenewing,
      isSandbox: (sub['domain'] as String?) == 'test' || isSandboxFallback,
      storeData: {
        'subscription_code': ?subCode,
        'email_token': ?emailToken,
        'plan_code': ?(planCode.isEmpty ? null : planCode),
        'customer_code': ?customerCode,
        'subscription_status': ?subStatus,
      },
      updatedAt: now,
    );
  }

  Future<_CachedPlan> _fetchPlan(String planCode) async {
    final now = _clock().toUtc();
    final cached = _planCache[planCode];
    if (cached != null && now.difference(cached.fetchedAt) < planCacheTtl) {
      return cached;
    }
    final data = await _apiJson('GET', '/plan/${Uri.encodeComponent(planCode)}');
    final plan = _CachedPlan(
      id: (data['id'] as num?)?.toInt(),
      code: (data['plan_code'] as String?) ?? planCode,
      amount: (data['amount'] as num).toInt(),
      currency: (data['currency'] as String).toUpperCase(),
      interval: (data['interval'] as String?) ?? 'monthly',
      name: data['name'] as String?,
      fetchedAt: now,
    );
    _planCache[planCode] = plan;
    return plan;
  }

  Future<Map<String, Object?>> _apiJson(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final data = await _rawRequest(method, path, body: body);
    if (data is! Map) {
      throw const StoreException(
        IapErrorCodes.storeUnavailable,
        'Unexpected Paystack data shape.',
        retryable: true,
      );
    }
    return data.cast<String, Object?>();
  }

  Future<List<Map<String, Object?>>> _apiGetList(
    String path, {
    Map<String, String>? query,
  }) async {
    final data = await _rawRequest('GET', path, query: query);
    if (data is! List) return const [];
    return [
      for (final item in data)
        if (item is Map) item.cast<String, Object?>(),
    ];
  }

  Future<Object?> _rawRequest(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final uri = _baseUrl.replace(
      path: path,
      queryParameters: query == null || query.isEmpty ? null : query,
    );
    final headers = <String, String>{
      'Authorization': 'Bearer $_secretKey',
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
    };

    final http.Response res;
    try {
      final future = switch (method) {
        'GET' => _http.get(uri, headers: headers),
        'POST' => _http.post(
          uri,
          headers: headers,
          body: jsonEncode(body ?? const {}),
        ),
        _ => throw UnsupportedError('Unsupported method $method'),
      };
      res = await future.timeout(requestTimeout);
    } on TimeoutException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack API request timed out: $e',
        retryable: true,
      );
    } on SocketException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack API network error: $e',
        retryable: true,
      );
    } on http.ClientException catch (e) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack API HTTP error: $e',
        retryable: true,
      );
    }

    if (res.statusCode == 429 || res.statusCode >= 500) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack API HTTP ${res.statusCode}: ${res.body}',
        retryable: true,
      );
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Paystack API authorization error (${res.statusCode}).',
        retryable: true,
      );
    }

    Map<String, Object?>? decoded;
    try {
      final raw = jsonDecode(res.body);
      if (raw is Map) decoded = raw.cast<String, Object?>();
    } catch (_) {}

    if (res.statusCode == 400 || res.statusCode == 404) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        (decoded?['message'] as String?) ??
            'Paystack rejected request (${res.statusCode}).',
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300 || decoded == null) {
      throw StoreException(
        IapErrorCodes.storeUnavailable,
        'Unexpected Paystack response (${res.statusCode}).',
        retryable: true,
      );
    }
    if (decoded['status'] != true) {
      throw StoreException(
        IapErrorCodes.invalidPurchase,
        (decoded['message'] as String?) ?? 'Paystack reported status=false.',
      );
    }
    return decoded['data'];
  }

  void close() {
    if (_ownsHttp) _http.close();
  }

  static String _subAlias(String code) => 'paystack:sub:$code';

  static String _customerPlanAlias(String customerCode, String planCode) =>
      'paystack:customer_plan:$customerCode:$planCode';

  static String _refFromKey(String key) {
    const prefix = 'paystack:';
    return key.startsWith(prefix) ? key.substring(prefix.length) : key;
  }

  static bool _isPendingStatus(String? s) =>
      s == 'pending' || s == 'ongoing' || s == 'processing' || s == 'queued';

  static String? _normalizeOptional(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  static String? _extractSubaccountCode(Map<String, Object?> json) {
    final s = json['subaccount'];
    if (s is String && s.isNotEmpty) return s;
    if (s is Map) {
      final code = s['subaccount_code'] as String?;
      if (code != null && code.isNotEmpty) return code;
    }
    return null;
  }

  static String? _extractCustomerCode(Map<String, Object?> json) {
    final c = json['customer'];
    if (c is Map) return c['customer_code'] as String?;
    return null;
  }

  static String? _extractPlanCode(Map<String, Object?> json) {
    final p = json['plan'];
    if (p is String) return p;
    if (p is Map) return p['plan_code'] as String?;
    final po = json['plan_object'];
    if (po is Map) return po['plan_code'] as String?;
    return null;
  }

  static Map<String, Object?>? _extractIapMetadata(Map<String, Object?> tx) {
    final meta = tx['metadata'];
    if (meta is! Map) return null;
    final iap = meta['iap_kit'];
    return iap is Map ? iap.cast<String, Object?>() : null;
  }

  static DateTime? _parseDate(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    return DateTime.tryParse(raw)?.toUtc();
  }

  static DateTime _addInterval(DateTime base, String interval) =>
      switch (interval.toLowerCase()) {
        'hourly' => base.add(const Duration(hours: 1)),
        'daily' => base.add(const Duration(days: 1)),
        'weekly' => base.add(const Duration(days: 7)),
        'quarterly' => DateTime.utc(
          base.year,
          base.month + 3,
          base.day,
          base.hour,
          base.minute,
          base.second,
        ),
        'biannually' => DateTime.utc(
          base.year,
          base.month + 6,
          base.day,
          base.hour,
          base.minute,
          base.second,
        ),
        'annually' => DateTime.utc(
          base.year + 1,
          base.month,
          base.day,
          base.hour,
          base.minute,
          base.second,
        ),
        _ => DateTime.utc(
          base.year,
          base.month + 1,
          base.day,
          base.hour,
          base.minute,
          base.second,
        ),
      };

  static String _hmacSha512Hex(List<int> body, String secret) {
    final hmac = Hmac(sha512, utf8.encode(secret));
    return hmac
        .convert(body)
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  static bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    if (ab.length != bb.length) return false;
    var diff = 0;
    for (var i = 0; i < ab.length; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }

  static String _deriveEventId(
    String event,
    Map<String, Object?> data,
    List<int> rawBody,
  ) {
    final bodyHash = sha256.convert(rawBody).toString();
    final id = data['id'] ?? data['subscription_code'] ?? data['reference'];
    final stamp = data['updatedAt'] ?? data['updated_at'] ?? '';
    return sha256
        .convert(utf8.encode('$event|$id|${data['status'] ?? ''}|$stamp|$bodyHash'))
        .toString();
  }

  static String? _extractClientIp(IapHttpRequest request) {
    final forwarded = request.header('x-forwarded-for');
    if (forwarded != null && forwarded.isNotEmpty) {
      return forwarded.split(',').first.trim();
    }
    return request.header('x-real-ip')?.trim();
  }
}

class _CachedPlan {
  const _CachedPlan({
    required this.id,
    required this.code,
    required this.amount,
    required this.currency,
    required this.interval,
    required this.name,
    required this.fetchedAt,
  });

  final int? id;
  final String code;
  final int amount;
  final String currency;
  final String interval;
  final String? name;
  final DateTime fetchedAt;
}
