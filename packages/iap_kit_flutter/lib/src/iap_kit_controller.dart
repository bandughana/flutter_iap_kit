import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:logging/logging.dart';

import 'backend.dart';
import 'models.dart';
import 'payment_provider.dart';
import 'store_billing_client.dart';
import 'ui/iap_paywall.dart';
import 'ui/paywall_config.dart';

/// Main client coordinator orchestrating native StoreKit 2 / Google Play
/// Billing purchases and pluggable Web/Desktop [PaymentProvider] checkouts
/// against an authoritative backend ([IapBackend]).
///
/// Always construct and call [initialize] early at app launch so unfinished
/// StoreKit/Play transactions replayed by the OS are verified cleanly.
class IapKit with WidgetsBindingObserver {
  /// Creates an [IapKit] billing controller.
  IapKit({
    required this.catalog,
    required this.backend,
    required String? Function() userIdProvider,
    String? Function()? userEmailProvider,
    StoreBillingClient? storeBillingClient,
    List<PaymentProvider> paymentProviders = const [],
    this.accountTokenNamespace = AccountToken.defaultNamespace,
    this.verifyRetryDelays = const [
      Duration(milliseconds: 250),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
    ],
    this.androidPackageName,
    this.defaultPaywallConfig,
    this.onEntitlementsUpdated,
    this.observeAppLifecycle = true,
    // ignore: prefer_initializing_formals
  }) : _userIdProvider = userIdProvider,
       // ignore: prefer_initializing_formals
       _userEmailProvider = userEmailProvider,
       _storeBillingClient =
           storeBillingClient ?? InAppPurchaseStoreBillingClient(),
       _paymentProviders = List.unmodifiable(paymentProviders) {
    _lastKnownUserId = _normalizedUserId();
  }

  static final _log = Logger('iap_kit.controller');

  /// Shared catalog mapping your internal product IDs to store IDs and
  /// Paystack configurations.
  final ProductCatalog catalog;

  /// Server RPC bridge used for all verification, entitlement, and Paystack
  /// checkout operations.
  final IapBackend backend;

  /// Namespace UUID used to derive opaque store `AccountToken`s.
  final String accountTokenNamespace;

  /// Backoff delays between retries when `/verify` fails with a transient
  /// network or 5xx/429 server error.
  final List<Duration> verifyRetryDelays;

  /// Optional Android application package name appended to Play's manage
  /// subscriptions deep link.
  final String? androidPackageName;

  /// Optional default UI configuration used when [IapPaywall.show],
  /// [IapPaywall.requireEntitlement], or `showPaywall` omits an explicit
  /// `config`.
  final IapPaywallConfig? defaultPaywallConfig;

  /// Optional hook called whenever authoritative [entitlements] change.
  final void Function(EntitlementSnapshot snapshot)? onEntitlementsUpdated;

  /// Whether to attach a [WidgetsBindingObserver] for foreground wake-ups.
  final bool observeAppLifecycle;

  final String? Function() _userIdProvider;
  final String? Function()? _userEmailProvider;
  final StoreBillingClient _storeBillingClient;
  final List<PaymentProvider> _paymentProviders;

  final ValueNotifier<EntitlementSnapshot?> _entitlements =
      ValueNotifier<EntitlementSnapshot?>(null);
  final StreamController<IapPurchaseEvent> _events =
      StreamController<IapPurchaseEvent>.broadcast();

  final Map<String, StoreProduct> _storeProductCache = {};
  final Set<String> _inFlightTxKeys = <String>{};
  final Map<String, StorePurchaseUpdate> _queuedLoggedOutUpdates = {};

  StreamSubscription<List<StorePurchaseUpdate>>? _purchaseSub;
  final List<StreamSubscription<IapPurchaseEvent>> _providerEventSubs = [];
  bool _initialized = false;
  bool _disposed = false;
  bool _observingLifecycle = false;
  bool _nativeStoreAvailable = false;
  String? _lastKnownUserId;

  /// Observable server-authoritative entitlements and credit balances for the
  /// signed-in user.
  ValueListenable<EntitlementSnapshot?> get entitlements => _entitlements;

  /// Broadcast stream of purchase, pending, cancellation, and error events.
  Stream<IapPurchaseEvent> get events => _events.stream;

  /// Current authenticated user ID, or `null` when signed out.
  String? get currentUserId => _normalizedUserId();

  /// Whether a signed-in user ID is currently present.
  bool get isSignedIn => _normalizedUserId() != null;

  /// Optional email address for the signed-in user (used to pre-fill Paystack
  /// receipts when provided).
  String? get currentUserEmail => _userEmailProvider?.call();

  /// Active payment store (`appStore`, `googlePlay`, `paystack`, or `null` if
  /// neither native billing nor a web/desktop [PaymentProvider] is available).
  IapStore? get activeStore {
    final nativeStore = _storeBillingClient.store;
    if (nativeStore != null && (_nativeStoreAvailable || !_initialized)) {
      return nativeStore;
    }
    if (_paymentProviders.isNotEmpty) {
      return _paymentProviders.first.store;
    }
    return nativeStore;
  }

  /// Whether purchases currently route through Apple App Store or Google Play.
  bool get usesNativeStore {
    final active = activeStore;
    return active != null && active == _storeBillingClient.store;
  }

  /// Initializes store stream listeners, checks native store availability, and
  /// loads current entitlements if a user is already signed in.
  Future<void> initialize() async {
    if (_initialized || _disposed) return;
    _initialized = true;

    if (observeAppLifecycle) {
      try {
        WidgetsBinding.instance.addObserver(this);
        _observingLifecycle = true;
      } catch (e) {
        _log.fine('WidgetsBinding unavailable; skipping lifecycle observer: $e');
      }
    }

    for (final provider in _paymentProviders) {
      _providerEventSubs.add(provider.events.listen(_emit));
    }

    if (_storeBillingClient.store != null) {
      _purchaseSub = _storeBillingClient.purchaseStream.listen(
        _handleStoreUpdates,
        onError: (Object error, StackTrace st) {
          _log.severe('Native purchaseStream error', error, st);
          _emit(
            IapPurchaseError(
              store: _storeBillingClient.store ?? IapStore.appStore,
              error: error,
            ),
          );
        },
      );
      try {
        _nativeStoreAvailable = await _storeBillingClient.isAvailable();
      } catch (e, st) {
        _log.warning('Failed checking native billing availability', e, st);
        _nativeStoreAvailable = false;
      }
    }

    final userId = _normalizedUserId();
    _lastKnownUserId = userId;
    if (userId != null) {
      try {
        await refreshEntitlements();
      } catch (e, st) {
        _log.warning('Initial entitlement fetch failed', e, st);
      }
    }
  }

  /// Loads localized storefront products for [activeStore].
  Future<List<IapProduct>> loadProducts() async {
    final store = activeStore;
    if (store == null) {
      return const [];
    }

    if (usesNativeStore) {
      final defs = catalog.forStore(store).toList();
      final storeIds = <String>{
        for (final def in defs)
          if (def.storeProductId(store) != null) def.storeProductId(store)!,
      };
      if (storeIds.isEmpty) return const [];

      final queried = await _storeBillingClient.queryProducts(storeIds);
      final byStoreId = <String, StoreProduct>{
        for (final p in queried) p.storeProductId: p,
      };
      _storeProductCache
        ..clear()
        ..addAll(byStoreId);

      final result = <IapProduct>[];
      for (final def in defs) {
        final sid = def.storeProductId(store);
        final raw = sid == null ? null : byStoreId[sid];
        if (raw == null) continue;

        final filteredOffers = _filterOffers(store, def, raw.offers);
        final primaryOffer =
            filteredOffers.isNotEmpty ? filteredOffers.first : null;
        final resolvedPhases =
            primaryOffer != null && primaryOffer.pricingPhases.isNotEmpty
            ? primaryOffer.pricingPhases
            : raw.pricingPhases;

        result.add(
          IapProduct(
            definition: def,
            store: store,
            storeProductId: raw.storeProductId,
            title: raw.title.isNotEmpty ? raw.title : (def.title ?? def.id),
            description: raw.description,
            price: primaryOffer?.recurringPrice ?? raw.price,
            rawPrice: primaryOffer?.recurringRawPrice ?? raw.rawPrice,
            currencyCode: primaryOffer?.recurringCurrencyCode ?? raw.currencyCode,
            billingPeriod:
                primaryOffer?.recurringBillingPeriod ?? raw.billingPeriod,
            pricingPhases: resolvedPhases,
            offers: filteredOffers,
          ),
        );
      }
      return result;
    }

    final provider = _providerForStore(store);
    if (provider == null) return const [];
    return provider.loadProducts(catalog);
  }

  /// Initiates a purchase for [product].
  ///
  /// For native StoreKit/Play purchases this opens the OS sheet and returns
  /// `null`; the final verified outcome arrives on [events] and updates
  /// [entitlements]. For [PaymentProvider] purchases (`PaystackCheckoutMode`
  /// `newTab` / `externalBrowser`), returns [IapPurchaseResult] once checkout
  /// settles or times out.
  Future<IapPurchaseResult?> buy(
    IapProduct product, {
    String? offerId,
    String? email,
    int quantity = 1,
    IapSubscriptionChange? subscriptionChange,
  }) async {
    final userId = _requireUserId();

    if (product.store == _storeBillingClient.store && usesNativeStore) {
      var raw = _storeProductCache[product.storeProductId];
      if (raw == null) {
        final queried = await _storeBillingClient.queryProducts({
          product.storeProductId,
        });
        for (final item in queried) {
          _storeProductCache[item.storeProductId] = item;
        }
        raw = _storeProductCache[product.storeProductId];
      }
      if (raw == null) {
        throw StateError('This plan is currently unavailable.');
      }

      IapSubscriptionChange? resolvedChange;
      if (subscriptionChange != null) {
        final oldDef = catalog.byId(subscriptionChange.oldProductId);
        final oldStoreId =
            oldDef?.storeProductId(product.store) ??
            subscriptionChange.oldProductId;
        resolvedChange = IapSubscriptionChange(
          oldProductId: oldStoreId,
          replacementMode: subscriptionChange.replacementMode,
        );
      }

      final token = AccountToken.forUser(
        userId,
        namespace: accountTokenNamespace,
      );
      await _storeBillingClient.buy(
        product: raw,
        productType: product.type,
        accountToken: token,
        offerId: offerId ??
            (product.offers.isNotEmpty ? product.offers.first.id : null),
        subscriptionChange: resolvedChange,
      );
      return null;
    }

    final provider = _providerForStore(product.store);
    if (provider == null) {
      throw UnsupportedError('Purchases are not supported on this platform.');
    }

    final res = await provider.buy(
      product: product.definition,
      userId: userId,
      email: email,
      quantity: quantity,
    );
    if (res != null) {
      _setEntitlements(res.entitlements);
    }
    return res;
  }

  /// Restores non-consumable/subscription purchases for the active account.
  Future<void> restorePurchases() async {
    final userId = _requireUserId();
    if (usesNativeStore) {
      final token = AccountToken.forUser(
        userId,
        namespace: accountTokenNamespace,
      );
      await _storeBillingClient.restorePurchases(accountToken: token);
      return;
    }
    await refreshEntitlements();
  }

  /// Refreshes [entitlements] from the server and notifies listeners.
  Future<EntitlementSnapshot> refreshEntitlements() async {
    _requireUserId();
    final snapshot = await backend.fetchEntitlements();
    _setEntitlements(snapshot);
    return snapshot;
  }

  /// Opens subscription management UI (native App Store / Google Play sheet or
  /// Paystack hosted management link).
  Future<bool> manageSubscriptions({String? productId}) async {
    if (usesNativeStore) {
      final store = _storeBillingClient.store!;
      final storeProductId = productId == null
          ? null
          : (catalog.byId(productId)?.storeProductId(store) ?? productId);
      return _storeBillingClient.openManageSubscriptions(
        storeProductId: storeProductId,
        androidPackageName: androidPackageName,
      );
    }

    final store = activeStore;
    final provider = store == null ? null : _providerForStore(store);
    final resolvedProductId = productId ?? _firstPaystackEntitlementProductId();
    if (provider == null || resolvedProductId == null) {
      return false;
    }
    final snapshot = await provider.manageSubscription(
      productId: resolvedProductId,
      cancel: false,
    );
    _setEntitlements(snapshot);
    return true;
  }

  String? _firstPaystackEntitlementProductId() {
    final current = _entitlements.value;
    if (current == null) return null;
    for (final e in current.entitlements) {
      if (e.store == IapStore.paystack && e.isActive) {
        return e.productId;
      }
    }
    return null;
  }

  /// Cancels auto-renewal on a Paystack subscription via the backend and
  /// updates [entitlements].
  Future<EntitlementSnapshot> cancelPaystackSubscription(
    String productId,
  ) async {
    _requireUserId();
    final provider = _providerForStore(IapStore.paystack);
    final EntitlementSnapshot snapshot;
    if (provider != null) {
      snapshot = await provider.manageSubscription(
        productId: productId,
        cancel: true,
      );
    } else {
      final res = await backend.managePaystackSubscription(
        PaystackManageRequest(productId: productId, cancel: true),
      );
      snapshot = res.entitlements;
    }
    _setEntitlements(snapshot);
    return snapshot;
  }

  /// Handles deep-link / web redirect callback URIs (e.g. `?reference=...`
  /// returned from Paystack checkout).
  Future<IapPurchaseResult?> handleLaunchUri(Uri uri) async {
    for (final provider in _paymentProviders) {
      final result = await provider.handleLaunchUri(uri);
      if (result != null) {
        _setEntitlements(result.entitlements);
        return result;
      }
    }
    return null;
  }

  /// Centralized convenience trigger equivalent to `IapPaywall.show`.
  Future<IapPaywallResult> showPaywall(
    BuildContext context, {
    IapPaywallConfig? config,
    bool useRootNavigator = true,
  }) => IapPaywall.show(
    context,
    iap: this,
    config: config,
    useRootNavigator: useRootNavigator,
  );

  /// Centralized feature gate equivalent to `IapPaywall.requireEntitlement`.
  Future<bool> requireEntitlement(
    BuildContext context, {
    required String entitlementId,
    FutureOr<void> Function()? onGranted,
    IapPaywallConfig? config,
    bool refreshIfUnknown = true,
    bool useRootNavigator = true,
  }) => IapPaywall.requireEntitlement(
    context,
    entitlementId: entitlementId,
    onGranted: onGranted,
    iap: this,
    config: config,
    refreshIfUnknown: refreshIfUnknown,
    useRootNavigator: useRootNavigator,
  );

  /// Notifies the controller that the app's signed-in user changed (sign-in,
  /// sign-out, or account switch).
  ///
  /// Clears stale entitlements on user change, replays any store transactions
  /// that arrived while signed out, and refreshes the new user's entitlements.
  Future<void> onUserChanged(String? newUserId) async {
    final normalized = (newUserId != null && newUserId.isNotEmpty)
        ? newUserId
        : null;
    if (normalized != _lastKnownUserId) {
      _entitlements.value = null;
      _lastKnownUserId = normalized;
    }
    if (normalized == null || _disposed) return;

    if (_queuedLoggedOutUpdates.isNotEmpty) {
      final queued = _queuedLoggedOutUpdates.values.toList();
      _queuedLoggedOutUpdates.clear();
      await _processUpdates(queued, explicitUserId: normalized);
    }

    await refreshEntitlements();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      for (final provider in _paymentProviders) {
        provider.onAppResumed();
      }
    }
  }

  /// Releases subscriptions, lifecycle observers, and child providers.
  void dispose() {
    if (_disposed) return;
    _disposed = true;

    if (_observingLifecycle) {
      try {
        WidgetsBinding.instance.removeObserver(this);
      } catch (_) {}
      _observingLifecycle = false;
    }

    unawaited(_purchaseSub?.cancel());
    for (final sub in _providerEventSubs) {
      unawaited(sub.cancel());
    }
    _providerEventSubs.clear();
    _storeBillingClient.dispose();
    for (final provider in _paymentProviders) {
      provider.dispose();
    }
    unawaited(_events.close());
    _entitlements.dispose();
  }

  void _handleStoreUpdates(List<StorePurchaseUpdate> updates) {
    unawaited(_processUpdates(updates));
  }

  Future<void> _processUpdates(
    List<StorePurchaseUpdate> updates, {
    String? explicitUserId,
  }) async {
    if (_disposed || updates.isEmpty) return;
    await Future.wait([
      for (final update in updates)
        _processSingleUpdate(update, explicitUserId: explicitUserId),
    ]);
  }

  Future<void> _processSingleUpdate(
    StorePurchaseUpdate update, {
    String? explicitUserId,
  }) async {
    final productDef = catalog.byStoreProductId(
      update.store,
      update.storeProductId,
    );
    final displayProductId = productDef?.id ?? update.storeProductId;
    final productType = productDef?.type ?? ProductType.nonConsumable;

    switch (update.status) {
      case StorePurchaseStatus.pending:
        _emit(
          IapPurchasePending(
            store: update.store,
            productId: displayProductId,
          ),
        );
        return;

      case StorePurchaseStatus.canceled:
        _emit(
          IapPurchaseCanceled(
            store: update.store,
            productId: displayProductId,
          ),
        );
        if (update.pendingCompletePurchase) {
          await _storeBillingClient.completePurchase(
            update,
            productType: productType,
          );
        }
        return;

      case StorePurchaseStatus.error:
        final rawCode = update.errorCode?.toLowerCase() ?? '';
        final rawMessage = update.errorMessage?.toLowerCase() ?? '';
        final isAlreadyOwned =
            rawCode.contains('already_owned') ||
            rawCode.contains('itemalreadyowned') ||
            rawMessage.contains('itemalreadyowned') ||
            rawMessage.contains('already_owned');
        _log.warning(
          'Store purchase error (${update.errorCode ?? 'unknown'}): '
          '${update.errorMessage ?? 'Purchase failed.'}',
        );
        _emit(
          IapPurchaseError(
            store: update.store,
            productId: displayProductId,
            error: isAlreadyOwned
                ? const IapApiError(
                    'already_owned',
                    'You already own this item.',
                    statusCode: 409,
                  )
                : StateError(
                    'Purchase could not be completed. Please try again.',
                  ),
          ),
        );
        if (update.pendingCompletePurchase) {
          await _storeBillingClient.completePurchase(
            update,
            productType: productType,
          );
        }
        if (isAlreadyOwned && usesNativeStore && _userIdProvider() != null) {
          unawaited(restorePurchases().catchError((Object _) {}));
        }
        return;

      case StorePurchaseStatus.purchased:
      case StorePurchaseStatus.restored:
        final txKey = _dedupKey(update);
        if (_inFlightTxKeys.contains(txKey)) {
          return;
        }

        final activeUserId = explicitUserId ?? _normalizedUserId();
        if (activeUserId == null) {
          _queuedLoggedOutUpdates[txKey] = update;
          _emit(
            IapPurchasePending(
              store: update.store,
              productId: displayProductId,
              message: 'Purchase queued until user signs in.',
            ),
          );
          return;
        }

        _inFlightTxKeys.add(txKey);
        try {
          final response = await _verifyWithRetries(
            VerifyPurchaseRequest(
              store: update.store,
              storeProductId: update.storeProductId,
              verificationData: update.verificationData,
              transactionId: update.purchaseId,
              isRestore: update.status == StorePurchaseStatus.restored,
            ),
          );

          _setEntitlements(response.entitlements);
          final resolvedProductId = response.productId ?? displayProductId;

          switch (response.outcome) {
            case VerificationOutcome.verified:
              _emit(
                IapPurchaseVerified(
                  store: update.store,
                  entitlements: response.entitlements,
                  productId: resolvedProductId,
                  isRestore: update.status == StorePurchaseStatus.restored,
                ),
              );
            case VerificationOutcome.pending:
              _emit(
                IapPurchasePending(
                  store: update.store,
                  productId: resolvedProductId,
                  message: response.message,
                ),
              );
            case VerificationOutcome.ownedByAnotherUser:
              _emit(
                IapPurchaseOwnedByAnotherUser(
                  store: update.store,
                  entitlements: response.entitlements,
                  productId: resolvedProductId,
                  message: response.message,
                ),
              );
            case VerificationOutcome.rejected:
              _emit(
                IapPurchaseRejected(
                  store: update.store,
                  entitlements: response.entitlements,
                  productId: resolvedProductId,
                  errorCode: response.errorCode,
                  message: response.message,
                ),
              );
          }

          if (response.finishTransaction) {
            await _storeBillingClient.completePurchase(
              update,
              productType: productType,
            );
          }
        } catch (e, st) {
          _log.warning('Failed verifying store purchase $txKey', e, st);
          _emit(
            IapPurchaseError(
              store: update.store,
              productId: displayProductId,
              error: e,
            ),
          );
        } finally {
          _inFlightTxKeys.remove(txKey);
        }
    }
  }

  Future<VerifyPurchaseResponse> _verifyWithRetries(
    VerifyPurchaseRequest request,
  ) async {
    var attempt = 0;
    while (true) {
      try {
        return await backend.verifyPurchase(request);
      } catch (e) {
        if (!_isTransientError(e) ||
            attempt >= verifyRetryDelays.length ||
            _disposed) {
          rethrow;
        }
        await Future<void>.delayed(verifyRetryDelays[attempt]);
        attempt++;
      }
    }
  }

  static bool _isTransientError(Object error) {
    if (error is TimeoutException || error is http.ClientException) {
      return true;
    }
    if (error is IapApiError) {
      return error.statusCode >= 500 || error.statusCode == 429;
    }
    return false;
  }

  static List<IapSubscriptionOffer> _filterOffers(
    IapStore store,
    ProductDefinition def,
    List<IapSubscriptionOffer> offers,
  ) {
    if (store != IapStore.googlePlay || def.googlePlayBasePlanIds.isEmpty) {
      return offers;
    }
    return [
      for (final offer in offers)
        if (offer.basePlanId != null &&
            def.googlePlayBasePlanIds.contains(offer.basePlanId))
          offer,
    ];
  }

  static String _dedupKey(StorePurchaseUpdate update) {
    if (update.purchaseId != null && update.purchaseId!.isNotEmpty) {
      return '${update.store.wireName}:${update.purchaseId}';
    }
    return '${update.store.wireName}:${update.storeProductId}:'
        '${update.verificationData.hashCode}';
  }

  PaymentProvider? _providerForStore(IapStore store) {
    for (final p in _paymentProviders) {
      if (p.store == store) return p;
    }
    return null;
  }

  String? _normalizedUserId() {
    final id = _userIdProvider();
    return (id == null || id.isEmpty) ? null : id;
  }

  String _requireUserId() {
    final id = _normalizedUserId();
    if (id == null) {
      throw StateError('No authenticated user available for IAP operation.');
    }
    return id;
  }

  void _setEntitlements(EntitlementSnapshot snapshot) {
    if (_disposed) return;
    _entitlements.value = snapshot;
    onEntitlementsUpdated?.call(snapshot);
  }

  void _emit(IapPurchaseEvent event) {
    if (!_disposed && !_events.isClosed) {
      _events.add(event);
    }
  }
}
