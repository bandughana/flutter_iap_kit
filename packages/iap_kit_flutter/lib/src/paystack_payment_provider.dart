import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:url_launcher/url_launcher.dart';

import 'backend.dart';
import 'models.dart';
import 'payment_provider.dart';

/// Function signature compatible with `url_launcher`'s `launchUrl`.
typedef IapUrlLauncher = Future<bool> Function(
  Uri url, {
  LaunchMode mode,
  String? webOnlyWindowName,
});

/// Pluggable [PaymentProvider] implementing Paystack hosted checkout for Flutter
/// Web and Desktop (and optionally non-Play Android builds).
///
/// Pricing and verification always come from your backend ([IapBackend]).
class PaystackPaymentProvider implements PaymentProvider {
  /// Creates a Paystack provider backed by [backend].
  PaystackPaymentProvider({
    required this.backend,
    PaystackCheckoutMode? checkoutMode,
    this.callbackUrl,
    this.defaultEmailProvider,
    IapUrlLauncher? urlLauncher,
    this.onEvent,
    this.pollIntervals = defaultPollIntervals,
    this.priceFormatter,
  }) : checkoutMode =
           checkoutMode ??
           (kIsWeb
               ? PaystackCheckoutMode.sameTab
               : PaystackCheckoutMode.externalBrowser),
       _launchUrl = urlLauncher ?? _defaultLaunchUrl;

  /// Default polling schedule when [checkoutMode] is `newTab` or
  /// `externalBrowser`.
  static const List<Duration> defaultPollIntervals = [
    Duration(seconds: 2),
    Duration(seconds: 2),
    Duration(seconds: 2),
    Duration(seconds: 2),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 4),
    Duration(seconds: 4),
    Duration(seconds: 4),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 8),
    Duration(seconds: 8),
    Duration(seconds: 8),
    Duration(seconds: 8),
  ];

  /// Server RPC bridge.
  final IapBackend backend;

  /// How hosted checkout URLs are presented to the user.
  final PaystackCheckoutMode checkoutMode;

  /// Optional redirect target URL after Paystack completes payment. Must be
  /// on the server's allow-list.
  final String? callbackUrl;

  /// Fallback provider returning customer e-mail if omitted from `buy(...)`.
  final String? Function()? defaultEmailProvider;

  /// Delays between background verification polls when [checkoutMode] keeps
  /// the Flutter app alive (`newTab` / `externalBrowser`).
  final List<Duration> pollIntervals;

  /// Optional custom display formatter for Paystack lowest-unit prices.
  final String Function(PaystackProductInfo info)? priceFormatter;

  /// Listener invoked for checkout and verification events.
  void Function(IapPurchaseEvent event)? onEvent;

  final IapUrlLauncher _launchUrl;
  final StreamController<IapPurchaseEvent> _eventsController =
      StreamController<IapPurchaseEvent>.broadcast();
  Completer<void>? _resumeSignal;
  bool _disposed = false;

  @override
  IapStore get store => IapStore.paystack;

  @override
  Stream<IapPurchaseEvent> get events => _eventsController.stream;

  @override
  Future<List<IapProduct>> loadProducts(ProductCatalog catalog) async {
    final res = await backend.fetchPaystackProducts();
    final byId = {for (final info in res.products) info.productId: info};

    final products = <IapProduct>[];
    for (final def in catalog.forStore(IapStore.paystack)) {
      final info = byId[def.id];
      final amount = info?.amount ?? def.paystack?.amount;
      final currency = info?.currency ?? def.paystack?.currency ?? '';
      final displayPrice = info != null && priceFormatter != null
          ? priceFormatter!(info)
          : (amount != null && currency.isNotEmpty)
          ? _formatLowestUnitPrice(amount, currency)
          : '';
      products.add(
        IapProduct(
          definition: def,
          store: IapStore.paystack,
          storeProductId: def.id,
          title: info?.name ?? def.title ?? def.id,
          description: '',
          price: displayPrice,
          rawPrice: amount == null
              ? null
              : _toMajorUnits(amount, currency),
          currencyCode: currency.isEmpty ? null : currency,
          interval: info?.interval,
          billingPeriod: _isoPeriodForPaystackInterval(info?.interval),
        ),
      );
    }
    return products;
  }

  static String? _isoPeriodForPaystackInterval(String? interval) {
    switch (interval?.trim().toLowerCase()) {
      case 'hourly':
        return 'PT1H';
      case 'daily':
        return 'P1D';
      case 'weekly':
        return 'P1W';
      case 'monthly':
        return 'P1M';
      case 'quarterly':
        return 'P3M';
      case 'biannually':
        return 'P6M';
      case 'annually':
      case 'yearly':
        return 'P1Y';
      default:
        return null;
    }
  }

  @override
  Future<IapPurchaseResult?> buy({
    required ProductDefinition product,
    required String userId,
    String? email,
    int quantity = 1,
  }) async {
    if (product.paystack == null) {
      throw ArgumentError(
        'Product "${product.id}" is not configured for Paystack.',
      );
    }
    final resolvedEmail = (email ?? defaultEmailProvider?.call())?.trim();
    if (resolvedEmail == null || resolvedEmail.isEmpty) {
      throw ArgumentError(
        'Paystack checkout requires a customer email address.',
      );
    }

    final checkout = await backend.createPaystackCheckout(
      PaystackCheckoutRequest(
        productId: product.id,
        email: resolvedEmail,
        callbackUrl: callbackUrl,
        quantity: quantity,
      ),
    );

    _emit(
      IapCheckoutLaunched(
        store: IapStore.paystack,
        productId: product.id,
        reference: checkout.reference,
        authorizationUrl: checkout.authorizationUrl,
      ),
    );

    final uri = Uri.parse(checkout.authorizationUrl);
    final launched = await switch (checkoutMode) {
      PaystackCheckoutMode.sameTab => _launchUrl(
        uri,
        mode: LaunchMode.platformDefault,
        webOnlyWindowName: '_self',
      ),
      PaystackCheckoutMode.newTab => _launchUrl(
        uri,
        mode: LaunchMode.platformDefault,
        webOnlyWindowName: '_blank',
      ),
      PaystackCheckoutMode.externalBrowser => _launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
        webOnlyWindowName: '_blank',
      ),
    };

    if (!launched) {
      final err = StateError(
        'Failed to launch Paystack checkout URL: ${checkout.authorizationUrl}',
      );
      _emit(
        IapPurchaseError(
          store: IapStore.paystack,
          productId: product.id,
          error: err,
        ),
      );
      throw err;
    }

    if (checkoutMode == PaystackCheckoutMode.sameTab) {
      return null;
    }

    return _pollVerification(
      reference: checkout.reference,
      storeProductId: product.id,
    );
  }

  @override
  Future<IapPurchaseResult?> handleLaunchUri(Uri uri) async {
    final reference =
        uri.queryParameters['reference'] ?? uri.queryParameters['trxref'];
    if (reference == null || reference.isEmpty) {
      return null;
    }
    final storeProductId = uri.queryParameters['product_id'] ?? '';
    return _verifyOnce(
      reference: reference,
      storeProductId: storeProductId,
    );
  }

  @override
  Future<EntitlementSnapshot> manageSubscription({
    required String productId,
    bool cancel = false,
  }) async {
    final res = await backend.managePaystackSubscription(
      PaystackManageRequest(productId: productId, cancel: cancel),
    );
    if (!cancel && res.manageUrl != null && res.manageUrl!.isNotEmpty) {
      await _launchUrl(
        Uri.parse(res.manageUrl!),
        mode: checkoutMode == PaystackCheckoutMode.externalBrowser
            ? LaunchMode.externalApplication
            : LaunchMode.platformDefault,
        webOnlyWindowName: checkoutMode == PaystackCheckoutMode.sameTab
            ? '_self'
            : '_blank',
      );
    }
    return res.entitlements;
  }

  @override
  void onAppResumed() {
    final waiter = _resumeSignal;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    onAppResumed();
    unawaited(_eventsController.close());
  }

  Future<IapPurchaseResult> _pollVerification({
    required String reference,
    required String storeProductId,
  }) async {
    var emittedPending = false;

    for (var i = 0; i < pollIntervals.length && !_disposed; i++) {
      await _waitOrResume(pollIntervals[i]);
      if (_disposed) break;

      final res = await _tryPollVerify(
        reference: reference,
        storeProductId: storeProductId,
      );
      if (res != null) {
        if (res.outcome != VerificationOutcome.pending) {
          return res;
        }
        if (!emittedPending) {
          emittedPending = true;
          _emit(
            IapPurchasePending(
              store: IapStore.paystack,
              productId: res.productId ?? storeProductId,
              message: res.message,
            ),
          );
        }
      }
    }

    final snapshot = await backend.fetchEntitlements();
    return IapPurchaseResult(
      outcome: VerificationOutcome.pending,
      entitlements: snapshot,
      productId: storeProductId,
      message: 'Checkout is still awaiting confirmation.',
    );
  }

  Future<bool> _waitOrResume(Duration delay) async {
    if (_disposed) return false;
    final resumeCompleter = Completer<void>();
    _resumeSignal = resumeCompleter;
    var wokeFromResume = false;
    try {
      await Future.any<void>([
        Future<void>.delayed(delay),
        resumeCompleter.future.then((_) {
          wokeFromResume = true;
        }),
      ]);
    } finally {
      if (identical(_resumeSignal, resumeCompleter)) {
        _resumeSignal = null;
      }
    }
    return wokeFromResume;
  }

  Future<IapPurchaseResult?> _tryPollVerify({
    required String reference,
    required String storeProductId,
  }) async {
    try {
      return await _verifyOnce(
        reference: reference,
        storeProductId: storeProductId,
        suppressPendingEvent: true,
      );
    } on IapApiError catch (e) {
      if (e.statusCode >= 500 || e.statusCode == 429) {
        return null;
      }
      _emit(
        IapPurchaseError(
          store: IapStore.paystack,
          productId: storeProductId,
          error: e,
        ),
      );
      rethrow;
    } on TimeoutException {
      return null;
    } on http.ClientException {
      return null;
    }
  }

  Future<IapPurchaseResult> _verifyOnce({
    required String reference,
    required String storeProductId,
    bool suppressPendingEvent = false,
  }) async {
    final res = await backend.verifyPurchase(
      VerifyPurchaseRequest(
        store: IapStore.paystack,
        storeProductId: storeProductId,
        verificationData: reference,
        transactionId: reference,
      ),
    );
    final resolvedProductId =
        res.productId ?? (storeProductId.isEmpty ? null : storeProductId);

    switch (res.outcome) {
      case VerificationOutcome.verified:
        _emit(
          IapPurchaseVerified(
            store: IapStore.paystack,
            entitlements: res.entitlements,
            productId: resolvedProductId,
          ),
        );
      case VerificationOutcome.pending:
        if (!suppressPendingEvent) {
          _emit(
            IapPurchasePending(
              store: IapStore.paystack,
              productId: resolvedProductId,
              message: res.message,
            ),
          );
        }
      case VerificationOutcome.ownedByAnotherUser:
        _emit(
          IapPurchaseOwnedByAnotherUser(
            store: IapStore.paystack,
            entitlements: res.entitlements,
            productId: resolvedProductId,
            message: res.message,
          ),
        );
      case VerificationOutcome.rejected:
        _emit(
          IapPurchaseRejected(
            store: IapStore.paystack,
            entitlements: res.entitlements,
            productId: resolvedProductId,
            errorCode: res.errorCode,
            message: res.message,
          ),
        );
    }

    return IapPurchaseResult(
      outcome: res.outcome,
      entitlements: res.entitlements,
      productId: resolvedProductId,
      errorCode: res.errorCode,
      message: res.message,
    );
  }

  void _emit(IapPurchaseEvent event) {
    if (!_disposed && !_eventsController.isClosed) {
      _eventsController.add(event);
    }
    onEvent?.call(event);
  }

  static Future<bool> _defaultLaunchUrl(
    Uri url, {
    LaunchMode mode = LaunchMode.platformDefault,
    String? webOnlyWindowName,
  }) => launchUrl(
    url,
    mode: mode,
    webOnlyWindowName: webOnlyWindowName,
  );

  static int _decimalDigits(String currency) {
    switch (currency.toUpperCase()) {
      case 'JPY':
      case 'XOF':
      case 'RWF':
        return 0;
      default:
        return 2;
    }
  }

  static double _toMajorUnits(int amount, String currency) {
    final digits = _decimalDigits(currency);
    if (digits == 0) return amount.toDouble();
    return amount / 100.0;
  }

  static String _formatLowestUnitPrice(int amount, String currency) {
    final digits = _decimalDigits(currency);
    final code = currency.toUpperCase();
    if (digits == 0) {
      return '$code $amount';
    }
    return '$code ${(amount / 100.0).toStringAsFixed(2)}';
  }
}
