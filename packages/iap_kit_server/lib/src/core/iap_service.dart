import 'dart:async';
import 'dart:math';

import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:logging/logging.dart';

import '../model/records.dart';
import '../repository/iap_repository.dart';
import 'entitlement_engine.dart';
import 'ports.dart';

/// What to do when a valid purchase is already bound to another user of
/// your app (e.g. same Apple ID / Google account, different app login).
enum OwnershipPolicy {
  /// Keep it with the first user (default; prevents entitlement sharing).
  reject,

  /// Move non-consumable/subscription ownership to the latest verifier
  /// (Apple's "restore to current account" behaviour). Consumable credits are
  /// never moved.
  transferToLatest,
}

/// Outcome of a webhook call, mapped to HTTP by [IapHttpHandler].
class WebhookResult {
  const WebhookResult(this.statusCode, this.message);
  final int statusCode;
  final String message;
}

/// The backend entry point. Holds no framework code – adapters (Relic,
/// Firebase Functions, Serverpod, Shelf, Dart Frog...) call into this,
/// usually via [IapHttpHandler].
class IapService {
  IapService({
    required this.catalog,
    required this.repository,
    this.appStore,
    this.googlePlay,
    this.paystack,
    this.ownershipPolicy = OwnershipPolicy.reject,
    this.accountTokenNamespace = AccountToken.defaultNamespace,
    this.enforceAccountToken = true,
    this.clawBackRevokedCredits = true,
    this.paystackCallbackUrls = const [],
    this.maxConsumableQuantity = 100,
    this.reconcileStaleAfter = const Duration(hours: 1),
    this.hooks = const IapHooks(),
    DateTime Function()? clock,
    Duration expiryLeeway = const Duration(seconds: 60),
  }) : _clock = clock ?? DateTime.now,
       _engine = EntitlementEngine(catalog: catalog, expiryLeeway: expiryLeeway);

  final ProductCatalog catalog;
  final IapRepository repository;
  final AppStoreGateway? appStore;
  final GooglePlayGateway? googlePlay;
  final PaystackGateway? paystack;
  final OwnershipPolicy ownershipPolicy;

  /// Must equal the namespace used by the Flutter client.
  final String accountTokenNamespace;

  /// Reject platform purchases whose appAccountToken/obfuscatedAccountId was
  /// set for a *different* user. Purchases without a token (offer codes,
  /// purchases made outside the app) are always accepted.
  final bool enforceAccountToken;

  /// Debit consumable credits when the store reports a refund/revocation.
  final bool clawBackRevokedCredits;

  /// Allowed Paystack `callback_url` prefixes (open-redirect protection).
  /// If empty, a client-supplied callback URL is rejected and the callback
  /// configured on the Paystack dashboard / module is used.
  final List<String> paystackCallbackUrls;

  final int maxConsumableQuantity;

  /// When reading entitlements, subscription records that look expired but
  /// were auto-renewing are re-synced with the store if not updated within
  /// this window (covers missed notifications). Null disables.
  final Duration? reconcileStaleAfter;

  final IapHooks hooks;

  final DateTime Function() _clock;
  final EntitlementEngine _engine;
  static final _log = Logger('iap_kit.service');
  static final _random = Random.secure();

  DateTime get _now => _clock().toUtc();

  // ---------------------------------------------------------------------------
  // Client-facing operations
  // ---------------------------------------------------------------------------

  /// Verifies a purchase reported by the client for authenticated [userId].
  Future<VerifyPurchaseResponse> verifyPurchase(
    String userId,
    VerifyPurchaseRequest request,
  ) async {
    final verifier = _verifier(request.store);
    final now = _now;
    final ctx = VerificationContext(
      userId: userId,
      expectedAccountToken: AccountToken.forUser(
        userId,
        namespace: accountTokenNamespace,
      ),
      catalog: catalog,
      repository: repository,
      now: now,
    );

    final StoreVerification verification;
    try {
      verification = await verifier.verify(request, ctx);
    } on StoreException catch (e) {
      if (e.retryable) {
        _log.warning('Transient verification failure: $e');
        throw IapApiError(
          e.code,
          _friendlyMessageForCode(e.code),
          statusCode: 503,
        );
      }
      _log.info('Rejected ${request.store.wireName} purchase for $userId: $e');
      return _response(userId, VerificationOutcome.rejected,
          finish: true,
          code: e.code,
          message: _friendlyMessageForCode(e.code));
    }

    final record = verification.record;
    if (enforceAccountToken &&
        record.store.isPlatformStore &&
        record.accountToken != null &&
        !AccountToken.matches(record.accountToken, ctx.expectedAccountToken)) {
      return _response(userId, VerificationOutcome.rejected,
          finish: true,
          productId: record.productId,
          code: IapErrorCodes.accountMismatch,
          message: 'Purchase was made for a different app account.');
    }

    final existing = await repository.findPurchaseByAnyKey(record.allKeys);
    final linked = record.linkedKey == null
        ? null
        : await repository.findPurchase(record.linkedKey!);
    final otherOwner = [existing?.userId, record.userId, linked?.userId]
        .firstWhere((o) => o != null && o != userId, orElse: () => null);

    if (otherOwner != null) {
      final canTransfer = ownershipPolicy == OwnershipPolicy.transferToLatest &&
          record.type != ProductType.consumable &&
          record.userId == null; // Paystack owner from metadata is final.
      if (!canTransfer) {
        _log.warning('Purchase ${record.key} owned by another user; '
            'verify attempt by $userId rejected.');
        return _response(userId, VerificationOutcome.ownedByAnotherUser,
            finish: true,
            productId: record.productId,
            code: IapErrorCodes.ownedByAnotherUser,
            message: 'This purchase is linked to another account.');
      }
      _log.info('Transferring ${record.key} from $otherOwner to $userId');
    }

    var merged = (existing == null ? record : existing.mergeStoreUpdate(record))
        .copyWith(userId: userId, updatedAt: now);
    if (linked != null && linked.key != merged.key) {
      await _supersede(linked, merged.key, newOwner: userId);
    }
    await _persist(merged, existing);
    merged = await _settle(merged, verification.afterGrant, existing);

    final state = merged.effectiveState(now, leeway: _engine.expiryLeeway);
    return switch (state) {
      PurchaseState.pending => _response(userId, VerificationOutcome.pending,
          finish: false, productId: merged.productId),
      PurchaseState.revoked => _response(userId, VerificationOutcome.rejected,
          finish: true,
          productId: merged.productId,
          code: IapErrorCodes.refunded,
          message: 'This purchase was refunded or revoked.'),
      _ => _response(userId, VerificationOutcome.verified,
          finish: true, productId: merged.productId),
    };
  }

  /// Current entitlements and balances for [userId].
  Future<EntitlementSnapshot> entitlements(String userId) async {
    var purchases = await repository.purchasesForUser(userId);
    if (reconcileStaleAfter != null) {
      purchases = await _reconcile(purchases);
    }
    return _engine.snapshot(
      userId: userId,
      purchases: purchases,
      balances: await repository.balances(userId),
      now: _now,
    );
  }

  /// Debits consumable credits (e.g. when the user spends coins).
  /// [idempotencyKey] makes retries safe. Throws
  /// [InsufficientCreditsException].
  Future<EntitlementSnapshot> spendCredits(
    String userId, {
    required String currency,
    required int amount,
    required String idempotencyKey,
  }) async {
    if (amount <= 0) throw ArgumentError.value(amount, 'amount');
    await repository.applyLedgerEntry(LedgerEntry(
      id: 'spend:$userId:$idempotencyKey',
      userId: userId,
      currency: currency,
      amount: -amount,
      createdAt: _now,
      reason: 'spend',
    ));
    return entitlements(userId);
  }

  /// Server-authoritative Paystack prices.
  Future<PaystackProductsResponse> paystackProducts() async =>
      PaystackProductsResponse(await _paystack.listProducts(catalog));

  /// Creates a Paystack checkout for [userId].
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    String userId,
    PaystackCheckoutRequest request,
  ) async {
    final gateway = _paystack;
    final product = catalog.byId(request.productId);
    final config = product?.paystack;
    if (product == null || config == null) {
      throw const IapApiError(
        IapErrorCodes.unknownProduct,
        'This plan is currently unavailable.',
      );
    }
    final callback = request.callbackUrl;
    if (callback != null &&
        !paystackCallbackUrls.any((prefix) => callback.startsWith(prefix))) {
      throw const IapApiError(
        IapErrorCodes.disallowedCallbackUrl,
        'We could not start checkout right now. Please try again.',
      );
    }
    if (!_looksLikeEmail(request.email)) {
      throw const IapApiError(
        IapErrorCodes.badRequest,
        'Please enter a valid email address.',
      );
    }
    final quantity = product.type == ProductType.consumable
        ? request.quantity
        : 1;
    if (quantity < 1 || quantity > maxConsumableQuantity) {
      throw const IapApiError(
        IapErrorCodes.badRequest,
        'Please enter a valid quantity.',
      );
    }
    if (product.type != ProductType.consumable) {
      final snapshot = await entitlements(userId);
      final alreadyOwned = product.entitlements.isNotEmpty &&
          product.entitlements.every(snapshot.isActive) &&
          (await repository.purchasesForUser(userId)).any((p) =>
              p.productId == product.id &&
              p.effectiveState(_now).grantsAccess);
      if (alreadyOwned) {
        throw const IapApiError('already_owned',
            'You already own this product.', statusCode: 409);
      }
    }

    final session = CheckoutSession(
      reference: _newReference(),
      userId: userId,
      productId: product.id,
      quantity: quantity,
      email: request.email.trim(),
      createdAt: _now,
      amount: config.amount == null ? null : config.amount! * quantity,
      currency: config.currency,
      planCode: config.planCode,
    );
    await repository.saveCheckoutSession(session);
    return gateway.initializeCheckout(session, product, callbackUrl: callback);
  }

  /// Returns a Paystack manage link, or cancels auto-renewal.
  Future<PaystackManageResponse> managePaystackSubscription(
    String userId,
    PaystackManageRequest request,
  ) async {
    final gateway = _paystack;
    final now = _now;
    final candidates = (await repository.purchasesForUser(userId))
        .where((p) =>
            p.store == IapStore.paystack &&
            p.productId == request.productId &&
            p.type == ProductType.subscription &&
            p.supersededBy == null)
        .toList()
      ..sort((a, b) => b.purchasedAt.compareTo(a.purchasedAt));
    if (candidates.isEmpty) {
      throw const IapApiError(
        IapErrorCodes.notFound,
        'No active subscription was found.',
        statusCode: 404,
      );
    }
    final record = candidates.first;
    String? url;
    if (request.cancel) {
      final updated = await gateway.cancel(record);
      final merged = record.mergeStoreUpdate(updated).copyWith(updatedAt: now);
      await _persist(merged, record);
    } else {
      url = await gateway.manageLink(record);
    }
    return PaystackManageResponse(
      manageUrl: url,
      entitlements: await entitlements(userId),
    );
  }

  // ---------------------------------------------------------------------------
  // Webhooks
  // ---------------------------------------------------------------------------

  Future<WebhookResult> handleNotification(
    IapStore store,
    IapHttpRequest request,
  ) async {
    final NotificationHandler? handler = switch (store) {
      IapStore.appStore => appStore,
      IapStore.googlePlay => googlePlay,
      IapStore.paystack => paystack,
    };
    if (handler == null) {
      return const WebhookResult(404, 'store not configured');
    }

    final StoreNotification notification;
    try {
      notification = await handler.parseNotification(
        request,
        NotificationContext(
          catalog: catalog,
          repository: repository,
          now: _now,
        ),
      );
    } on StoreException catch (e) {
      if (e.code == IapErrorCodes.invalidSignature) {
        _log.warning('Rejected unauthenticated ${store.wireName} webhook: $e');
        return const WebhookResult(401, 'invalid signature');
      }
      if (e.retryable) {
        _log.warning('Transient ${store.wireName} webhook failure: $e');
        return const WebhookResult(503, 'retry later');
      }
      // Authentic but not actionable (unknown product, other app, ...).
      // Acknowledge so the sender does not retry forever.
      _log.info('Ignored ${store.wireName} webhook: $e');
      return WebhookResult(200, 'ignored: ${e.code}');
    }

    if (await repository.isEventProcessed(notification.eventId)) {
      return const WebhookResult(200, 'duplicate');
    }
    try {
      for (final update in notification.updates) {
        await _applyStoreUpdate(update);
      }
    } on StoreException catch (e) {
      _log.warning('Failed applying ${store.wireName} notification: $e');
      return WebhookResult(e.retryable ? 503 : 200, e.message);
    }
    await repository.tryMarkEventProcessed(
      notification.eventId,
      type: notification.type,
    );
    await hooks.onNotification?.call(store, notification);
    return WebhookResult(200, 'ok: ${notification.type}');
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  Future<void> _applyStoreUpdate(StoreVerification update) async {
    final now = _now;
    final record = update.record;
    final existing = await repository.findPurchaseByAnyKey(record.allKeys);
    final linked = record.linkedKey == null
        ? null
        : await repository.findPurchase(record.linkedKey!);
    final userId = existing?.userId ?? record.userId ?? linked?.userId;
    var merged = (existing == null ? record : existing.mergeStoreUpdate(record))
        .copyWith(userId: userId, updatedAt: now);
    if (linked != null && linked.key != merged.key) {
      await _supersede(linked, merged.key);
    }
    await _persist(merged, existing);
    if (userId != null) {
      await _settle(merged, update.afterGrant, existing);
    } else {
      _log.info('Stored unowned ${merged.key}; will bind on client verify.');
    }
  }

  /// Grants credits, claws back refunds, and runs post-grant store actions.
  Future<PurchaseRecord> _settle(
    PurchaseRecord record,
    PostGrantAction? afterGrant,
    PurchaseRecord? previous,
  ) async {
    final now = _now;
    final userId = record.userId!;
    final state = record.effectiveState(now, leeway: _engine.expiryLeeway);

    if (record.type == ProductType.consumable) {
      final credits = catalog.byId(record.productId)?.credits;
      if (credits != null &&
          state == PurchaseState.active &&
          !record.creditsGranted) {
        await repository.applyLedgerEntry(LedgerEntry(
          id: 'purchase:${record.key}',
          userId: userId,
          currency: credits.currency,
          amount: credits.amount * record.quantity,
          createdAt: now,
          reason: 'purchase',
          purchaseKey: record.key,
        ));
        final granted = record.copyWith(creditsGranted: true, updatedAt: now);
        await _persist(granted, record);
        record = granted;
      } else if (credits != null &&
          state == PurchaseState.revoked &&
          record.creditsGranted &&
          clawBackRevokedCredits) {
        await repository.applyLedgerEntry(
          LedgerEntry(
            id: 'revocation:${record.key}',
            userId: userId,
            currency: credits.currency,
            amount: -(credits.amount * record.quantity),
            createdAt: now,
            reason: 'revocation',
            purchaseKey: record.key,
          ),
          allowNegativeBalance: true,
        );
      }
    }

    if (afterGrant != null && state.grantsAccess) {
      try {
        final updated = await afterGrant(record);
        if (updated.acknowledged != record.acknowledged ||
            updated.consumed != record.consumed) {
          final next = updated.copyWith(updatedAt: now);
          await _persist(next, record);
          record = next;
        }
      } catch (e, st) {
        // Grant is already durable; the client's completePurchase and the
        // next store event will retry acknowledgement/consumption.
        _log.severe('Post-grant action failed for ${record.key}', e, st);
      }
    }
    return record;
  }

  Future<void> _supersede(
    PurchaseRecord linked,
    String newKey, {
    String? newOwner,
  }) async {
    if (linked.supersededBy == newKey) return;
    final updated = linked.copyWith(
      supersededBy: newKey,
      userId: newOwner,
      updatedAt: _now,
    );
    await _persist(updated, linked);
  }

  Future<void> _persist(PurchaseRecord record, PurchaseRecord? previous) async {
    await repository.upsertPurchase(record);
    await hooks.onPurchaseUpdated?.call(record, previous);
  }

  Future<List<PurchaseRecord>> _reconcile(List<PurchaseRecord> purchases) async {
    final now = _now;
    final out = <PurchaseRecord>[];
    for (final p in purchases) {
      final stale = p.type == ProductType.subscription &&
          p.supersededBy == null &&
          p.autoRenewing &&
          p.state.grantsAccess &&
          !p.effectiveState(now, leeway: _engine.expiryLeeway).grantsAccess &&
          now.difference(p.updatedAt) > reconcileStaleAfter!;
      final verifier = stale ? _verifierOrNull(p.store) : null;
      if (verifier == null) {
        out.add(p);
        continue;
      }
      try {
        final fresh = await verifier.refresh(p, catalog);
        var merged = p.mergeStoreUpdate(fresh.record).copyWith(updatedAt: now);
        await _persist(merged, p);
        if (merged.userId != null) {
          merged = await _settle(merged, fresh.afterGrant, p);
        }
        out.add(merged);
      } catch (e) {
        _log.warning('Reconciliation failed for ${p.key}: $e');
        out.add(p.copyWith(updatedAt: now));
        await repository.upsertPurchase(p.copyWith(updatedAt: now));
      }
    }
    return out;
  }

  Future<VerifyPurchaseResponse> _response(
    String userId,
    VerificationOutcome outcome, {
    required bool finish,
    String? productId,
    String? code,
    String? message,
  }) async => VerifyPurchaseResponse(
    outcome: outcome,
    finishTransaction: finish,
    entitlements: await entitlements(userId),
    productId: productId,
    errorCode: code,
    message: message,
  );

  PurchaseVerifier _verifier(IapStore store) =>
      _verifierOrNull(store) ??
      (throw const IapApiError(
        IapErrorCodes.storeNotConfigured,
        'Purchases are currently unavailable. Please try again later.',
      ));

  PurchaseVerifier? _verifierOrNull(IapStore store) => switch (store) {
    IapStore.appStore => appStore,
    IapStore.googlePlay => googlePlay,
    IapStore.paystack => paystack,
  };

  PaystackGateway get _paystack =>
      paystack ??
      (throw const IapApiError(
        IapErrorCodes.storeNotConfigured,
        'Purchases are currently unavailable. Please try again later.',
      ));

  static String _friendlyMessageForCode(String code) => switch (code) {
    IapErrorCodes.unauthenticated => 'Please sign in to continue.',
    IapErrorCodes.badRequest =>
      'We could not process that request. Please try again.',
    IapErrorCodes.notFound =>
      'We could not find that subscription or purchase.',
    IapErrorCodes.unknownProduct => 'This plan is currently unavailable.',
    IapErrorCodes.storeNotConfigured =>
      'Purchases are currently unavailable. Please try again later.',
    IapErrorCodes.invalidSignature || IapErrorCodes.invalidPurchase =>
      'We could not verify this purchase. Please try again.',
    IapErrorCodes.wrongApp => 'This purchase cannot be used with this app.',
    IapErrorCodes.wrongEnvironment =>
      'We could not verify this purchase right now. Please try again.',
    IapErrorCodes.accountMismatch =>
      'This purchase does not match your current account.',
    IapErrorCodes.ownedByAnotherUser =>
      'This purchase is already linked to another account.',
    IapErrorCodes.refunded => 'This purchase has been refunded.',
    IapErrorCodes.expired => 'This subscription has expired.',
    IapErrorCodes.storeUnavailable =>
      'Purchases are temporarily unavailable. Please try again shortly.',
    IapErrorCodes.disallowedCallbackUrl =>
      'We could not start checkout right now. Please try again.',
    _ => 'Something went wrong. Please try again.',
  };

  static String _newReference() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return 'iapk_${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  static bool _looksLikeEmail(String v) =>
      RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(v.trim());
}
