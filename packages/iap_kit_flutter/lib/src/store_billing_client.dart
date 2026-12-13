import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart'
    show RecurrenceMode, ReplacementMode;
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart'
    show SK2SubscriptionPeriod, SK2SubscriptionPeriodUnit;
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart'
    show
        SKProductDiscountPaymentMode,
        SKProductSubscriptionPeriodWrapper,
        SKSubscriptionPeriodUnit;
import 'package:logging/logging.dart';
import 'package:url_launcher/url_launcher.dart';

import 'models.dart';
import 'paystack_payment_provider.dart';

/// Raw store product details returned by [StoreBillingClient.queryProducts].
@immutable
class StoreProduct {
  /// Creates a platform-neutral product descriptor.
  const StoreProduct({
    required this.storeProductId,
    required this.title,
    required this.description,
    required this.price,
    required this.rawPrice,
    required this.currencyCode,
    this.billingPeriod,
    this.pricingPhases = const [],
    this.offers = const [],
    this.nativeDetails,
  });

  /// Identifier registered in App Store Connect or Google Play Console.
  final String storeProductId;

  /// Store-localized product title.
  final String title;

  /// Store-localized product description.
  final String description;

  /// Store-formatted display price.
  final String price;

  /// Price in major currency units.
  final double rawPrice;

  /// ISO 4217 currency code.
  final String currencyCode;

  /// ISO 8601 billing period (for example `P1M`), when available.
  final String? billingPeriod;

  /// Ordered pricing phases extracted from StoreKit or Google Play.
  final List<IapPricingPhase> pricingPhases;

  /// Subscription offers / Google Play base plans attached to this product.
  final List<IapSubscriptionOffer> offers;

  /// Opaque underlying store object passed back to [StoreBillingClient.buy].
  final Object? nativeDetails;
}

/// Platform-neutral status mirroring `in_app_purchase`'s `PurchaseStatus`.
enum StorePurchaseStatus {
  pending,
  purchased,
  restored,
  canceled,
  error,
}

/// Platform-neutral representation of a native store transaction update.
@immutable
class StorePurchaseUpdate {
  /// Creates a store transaction update.
  const StorePurchaseUpdate({
    required this.store,
    required this.storeProductId,
    required this.verificationData,
    required this.status,
    required this.pendingCompletePurchase,
    this.purchaseId,
    this.errorCode,
    this.errorMessage,
    this.rawPurchase,
  });

  /// Store emitting this update (`appStore` or `googlePlay`).
  final IapStore store;

  /// Transaction / order identifier, if issued by the store.
  final String? purchaseId;

  /// Store product identifier.
  final String storeProductId;

  /// Signed payload (StoreKit 2 JWS) or purchaseToken (Google Play).
  final String verificationData;

  /// Current store lifecycle status.
  final StorePurchaseStatus status;

  /// Whether the platform store still requires explicit transaction
  /// completion / acknowledgment.
  final bool pendingCompletePurchase;

  /// Error code if [status] is [StorePurchaseStatus.error].
  final String? errorCode;

  /// Error details if [status] is [StorePurchaseStatus.error].
  final String? errorMessage;

  /// Raw `PurchaseDetails` instance for completion/acknowledgment.
  final Object? rawPurchase;
}

/// Seam abstracting `package:in_app_purchase` and native store plugins so
/// [IapKit] remains deterministic and unit-testable without native channels.
abstract interface class StoreBillingClient {
  /// Native store active on the current device (`appStore`, `googlePlay`, or
  /// `null` on web/Windows/Linux).
  IapStore? get store;

  /// Stream of native transaction updates emitted as purchases occur, restore,
  /// or replay from the store queue.
  Stream<List<StorePurchaseUpdate>> get purchaseStream;

  /// Returns whether the native store is ready to accept payments.
  Future<bool> isAvailable();

  /// Queries store product pricing metadata for [storeProductIds].
  Future<List<StoreProduct>> queryProducts(Set<String> storeProductIds);

  /// Launches the native purchase sheet with obfuscated [accountToken].
  Future<bool> buy({
    required StoreProduct product,
    required ProductType productType,
    required String accountToken,
    String? offerId,
    IapSubscriptionChange? subscriptionChange,
  });

  /// Finishes or acknowledges a processed transaction with the store.
  Future<void> completePurchase(
    StorePurchaseUpdate purchase, {
    required ProductType productType,
  });

  /// Asks the native store to replay past active/owned purchases with optional
  /// [accountToken].
  Future<void> restorePurchases({required String accountToken});

  /// Opens Apple's / Google's native subscription management sheet or URL.
  Future<bool> openManageSubscriptions({
    String? storeProductId,
    String? androidPackageName,
  });

  /// Releases any internal stream subscriptions.
  void dispose();
}

/// Default [StoreBillingClient] delegating to `in_app_purchase`,
/// `in_app_purchase_android`, `in_app_purchase_storekit`, and `url_launcher`.
///
/// Strictly avoids `dart:io` so Flutter Web builds compile cleanly.
class InAppPurchaseStoreBillingClient implements StoreBillingClient {
  /// Creates a native store billing bridge.
  InAppPurchaseStoreBillingClient({
    InAppPurchase? iap,
    IapUrlLauncher? urlLauncher,
    @visibleForTesting TargetPlatform? targetPlatformOverride,
    @visibleForTesting bool? isWebOverride,
  }) : _iapOverride = iap,
       _launchUrl = urlLauncher ?? _defaultLaunchUrl,
       // ignore: prefer_initializing_formals
       _targetPlatformOverride = targetPlatformOverride,
       // ignore: prefer_initializing_formals
       _isWebOverride = isWebOverride;

  static final _log = Logger('iap_kit.store_billing');

  final InAppPurchase? _iapOverride;
  final IapUrlLauncher _launchUrl;
  final TargetPlatform? _targetPlatformOverride;
  final bool? _isWebOverride;

  bool get _isWeb => _isWebOverride ?? kIsWeb;
  TargetPlatform get _platform => _targetPlatformOverride ?? defaultTargetPlatform;

  InAppPurchase get _iap => _iapOverride ?? InAppPurchase.instance;

  @override
  IapStore? get store {
    if (_isWeb) return null;
    return switch (_platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => IapStore.appStore,
      TargetPlatform.android => IapStore.googlePlay,
      _ => null,
    };
  }

  @override
  Stream<List<StorePurchaseUpdate>> get purchaseStream {
    final activeStore = store;
    if (activeStore == null) {
      return const Stream<List<StorePurchaseUpdate>>.empty();
    }
    return _iap.purchaseStream.map(
      (list) => [
        for (final details in list) _mapPurchaseDetails(activeStore, details),
      ],
    );
  }

  @override
  Future<bool> isAvailable() async {
    if (store == null) return false;
    return _iap.isAvailable();
  }

  @override
  Future<List<StoreProduct>> queryProducts(Set<String> storeProductIds) async {
    final activeStore = store;
    if (activeStore == null || storeProductIds.isEmpty) {
      return const [];
    }

    final response = await _iap.queryProductDetails(storeProductIds);
    if (response.error != null) {
      _log.warning(
        'Store queryProductDetails error (${response.error!.code}): '
        '${response.error!.message}',
      );
    }
    if (response.notFoundIDs.isNotEmpty) {
      _log.info('Store product IDs not found: ${response.notFoundIDs}');
    }

    final grouped = <String, List<ProductDetails>>{};
    for (final details in response.productDetails) {
      grouped.putIfAbsent(details.id, () => []).add(details);
    }

    final products = <StoreProduct>[];
    for (final entry in grouped.entries) {
      final list = entry.value;
      final primary = list.first;
      final offers = <IapSubscriptionOffer>[];
      final androidOffersByToken = <String, GooglePlayProductDetails>{};

      for (final item in list) {
        if (item is GooglePlayProductDetails &&
            item.subscriptionIndex != null &&
            item.productDetails.subscriptionOfferDetails != null) {
          final subOffer =
              item.productDetails.subscriptionOfferDetails![item.subscriptionIndex!];
          final phases = <IapPricingPhase>[
            for (final p in subOffer.pricingPhases)
              IapPricingPhase(
                formattedPrice: p.formattedPrice,
                rawPrice: p.priceAmountMicros / 1000000.0,
                currencyCode: p.priceCurrencyCode,
                billingPeriod: p.billingPeriod,
                billingCycleCount: p.billingCycleCount,
                recurrenceMode: _mapRecurrenceMode(p.recurrenceMode),
              ),
          ];
          final recurring = _pickRecurringPhase(phases);
          androidOffersByToken[subOffer.offerIdToken] = item;
          offers.add(
            IapSubscriptionOffer(
              id: subOffer.offerIdToken,
              basePlanId: subOffer.basePlanId,
              offerId: subOffer.offerId,
              offerTags: subOffer.offerTags,
              price: recurring?.formattedPrice ?? item.price,
              rawPrice: recurring?.rawPrice ?? item.rawPrice,
              currencyCode: recurring?.currencyCode ?? item.currencyCode,
              billingPeriod: recurring?.billingPeriod,
              pricingPhases: phases,
            ),
          );
        }
      }

      String? primaryPeriod;
      var productPhases = const <IapPricingPhase>[];
      if (offers.isNotEmpty) {
        primaryPeriod = offers.first.recurringBillingPeriod;
        productPhases = offers.first.pricingPhases;
      } else if (primary is AppStoreProduct2Details) {
        final sk2Period = primary.sk2Product.subscription?.subscriptionPeriod;
        if (sk2Period != null) {
          primaryPeriod = _isoPeriodFromSk2(sk2Period);
          productPhases = [
            IapPricingPhase(
              formattedPrice: primary.price,
              rawPrice: primary.rawPrice,
              currencyCode: primary.currencyCode,
              billingPeriod: primaryPeriod,
            ),
          ];
        }
      } else if (primary is AppStoreProductDetails) {
        final skPeriod = primary.skProduct.subscriptionPeriod;
        if (skPeriod != null) {
          primaryPeriod = _isoPeriodFromSk1(skPeriod);
          final phases = <IapPricingPhase>[];
          final intro = primary.skProduct.introductoryPrice;
          if (intro != null) {
            final introRaw = double.tryParse(intro.price) ?? 0.0;
            final introFormatted =
                intro.paymentMode == SKProductDiscountPaymentMode.freeTrail ||
                    introRaw <= 0
                ? 'Free'
                : '${intro.priceLocale.currencySymbol}${intro.price}';
            phases.add(
              IapPricingPhase(
                formattedPrice: introFormatted,
                rawPrice: intro.paymentMode ==
                        SKProductDiscountPaymentMode.freeTrail
                    ? 0.0
                    : introRaw,
                currencyCode: intro.priceLocale.currencyCode,
                billingPeriod: _isoPeriodFromSk1(intro.subscriptionPeriod),
                billingCycleCount: intro.numberOfPeriods,
                recurrenceMode: IapRecurrenceMode.finiteRecurring,
              ),
            );
          }
          phases.add(
            IapPricingPhase(
              formattedPrice: primary.price,
              rawPrice: primary.rawPrice,
              currencyCode: primary.currencyCode,
              billingPeriod: primaryPeriod,
            ),
          );
          productPhases = phases;
        }
      }

      final primaryRecurring = offers.isNotEmpty ? offers.first : null;
      products.add(
        StoreProduct(
          storeProductId: primary.id,
          title: primary.title,
          description: primary.description,
          price: primaryRecurring?.recurringPrice ?? primary.price,
          rawPrice: primaryRecurring?.recurringRawPrice ?? primary.rawPrice,
          currencyCode:
              primaryRecurring?.recurringCurrencyCode ?? primary.currencyCode,
          billingPeriod: primaryPeriod,
          pricingPhases: productPhases,
          offers: offers,
          nativeDetails: androidOffersByToken.isNotEmpty
              ? _BundledAndroidDetails(primary, androidOffersByToken)
              : primary,
        ),
      );
    }
    return products;
  }

  @override
  Future<bool> buy({
    required StoreProduct product,
    required ProductType productType,
    required String accountToken,
    String? offerId,
    IapSubscriptionChange? subscriptionChange,
  }) async {
    final activeStore = store;
    if (activeStore == null) {
      throw UnsupportedError('No native store available on this platform.');
    }

    final ProductDetails selectedDetails;
    final native = product.nativeDetails;
    if (native is _BundledAndroidDetails) {
      selectedDetails = (offerId != null ? native.byOfferToken[offerId] : null) ??
          native.primary;
    } else if (native is ProductDetails) {
      selectedDetails = native;
    } else {
      throw ArgumentError(
        'StoreProduct "${product.storeProductId}" is missing nativeDetails.',
      );
    }

    final PurchaseParam purchaseParam;
    if (activeStore == IapStore.googlePlay) {
      ChangeSubscriptionParam? changeParam;
      if (subscriptionChange != null) {
        changeParam = await _resolveAndroidSubscriptionChange(
          subscriptionChange,
          accountToken: accountToken,
        );
      }

      String? resolvedOfferToken = offerId;
      if (resolvedOfferToken == null &&
          selectedDetails is GooglePlayProductDetails) {
        resolvedOfferToken = selectedDetails.offerToken;
      }

      purchaseParam = GooglePlayPurchaseParam(
        productDetails: selectedDetails,
        applicationUserName: accountToken,
        offerToken: productType == ProductType.subscription
            ? resolvedOfferToken
            : null,
        changeSubscriptionParam: changeParam,
      );
    } else {
      purchaseParam = PurchaseParam(
        productDetails: selectedDetails,
        applicationUserName: accountToken,
      );
    }

    if (productType == ProductType.consumable) {
      // Google Play: autoConsume must be false because the server verifies
      // first, credits the ledger idempotently, and consumes via Play API.
      // App Store: InAppPurchaseStoreKitPlatform.buyConsumable asserts
      // autoConsume == true (transactions are still only finished when
      // completePurchase is called after server verification).
      return _iap.buyConsumable(
        purchaseParam: purchaseParam,
        autoConsume: activeStore != IapStore.googlePlay,
      );
    }

    return _iap.buyNonConsumable(purchaseParam: purchaseParam);
  }

  @override
  Future<void> completePurchase(
    StorePurchaseUpdate purchase, {
    required ProductType productType,
  }) async {
    final raw = purchase.rawPurchase;
    if (raw is! PurchaseDetails) return;

    // On Android, Play consumables are consumed server-side. Calling
    // completePurchase() calls acknowledgePurchase(), which rejects consumed
    // purchases and is unnecessary when the backend already handles consume.
    if (purchase.store == IapStore.googlePlay &&
        productType == ProductType.consumable) {
      return;
    }

    if (!purchase.pendingCompletePurchase) {
      return;
    }

    try {
      await _iap.completePurchase(raw);
    } on PlatformException catch (e) {
      if (purchase.store == IapStore.googlePlay &&
          (e.code.contains('ITEM_NOT_OWNED') ||
              (e.message ?? '').toLowerCase().contains('already owned') ||
              (e.message ?? '').toLowerCase().contains('acknowledged'))) {
        _log.fine('Ignoring non-fatal Android completePurchase error: $e');
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> restorePurchases({required String accountToken}) {
    return _iap.restorePurchases(applicationUserName: accountToken);
  }

  @override
  Future<bool> openManageSubscriptions({
    String? storeProductId,
    String? androidPackageName,
  }) async {
    if (_isWeb) return false;

    if (_platform == TargetPlatform.iOS) {
      try {
        final addition = _iap
            .getPlatformAddition<InAppPurchaseStoreKitPlatformAddition?>();
        if (addition != null) {
          await addition.showManageSubscriptions();
          return true;
        }
      } on MissingPluginException {
        // Fall through to App Store web URL below.
      } on PlatformException catch (e) {
        _log.info('showManageSubscriptions fell back to URL: $e');
      }
      return _launchUrl(
        Uri.parse('https://apps.apple.com/account/subscriptions'),
        mode: LaunchMode.externalApplication,
      );
    }

    if (_platform == TargetPlatform.macOS) {
      return _launchUrl(
        Uri.parse('https://apps.apple.com/account/subscriptions'),
        mode: LaunchMode.externalApplication,
      );
    }

    if (_platform == TargetPlatform.android) {
      final params = <String, String>{};
      if (storeProductId != null && storeProductId.isNotEmpty) {
        params['sku'] = storeProductId;
      }
      if (androidPackageName != null && androidPackageName.isNotEmpty) {
        params['package'] = androidPackageName;
      }
      final uri = Uri(
        scheme: 'https',
        host: 'play.google.com',
        path: '/store/account/subscriptions',
        queryParameters: params.isEmpty ? null : params,
      );
      return _launchUrl(uri, mode: LaunchMode.externalApplication);
    }

    return false;
  }

  @override
  void dispose() {}

  Future<ChangeSubscriptionParam?> _resolveAndroidSubscriptionChange(
    IapSubscriptionChange change, {
    required String accountToken,
  }) async {
    try {
      final addition = _iap
          .getPlatformAddition<InAppPurchaseAndroidPlatformAddition?>();
      if (addition == null) return null;
      final past = await addition.queryPastPurchases(
        applicationUserName: accountToken,
      );
      for (final p in past.pastPurchases) {
        if (p.productID == change.oldProductId) {
          return ChangeSubscriptionParam(
            oldPurchaseDetails: p,
            replacementMode: _mapReplacementMode(change.replacementMode),
          );
        }
      }
    } catch (e) {
      _log.warning('Failed querying Android past purchases for replacement: $e');
    }
    return null;
  }

  static ReplacementMode _mapReplacementMode(IapReplacementMode mode) =>
      switch (mode) {
        IapReplacementMode.unknownReplacementMode =>
          ReplacementMode.unknownReplacementMode,
        IapReplacementMode.withTimeProration => ReplacementMode.withTimeProration,
        IapReplacementMode.chargeProratedPrice =>
          ReplacementMode.chargeProratedPrice,
        IapReplacementMode.withoutProration => ReplacementMode.withoutProration,
        IapReplacementMode.deferred => ReplacementMode.deferred,
        IapReplacementMode.chargeFullPrice => ReplacementMode.chargeFullPrice,
      };

  static StorePurchaseUpdate _mapPurchaseDetails(
    IapStore store,
    PurchaseDetails details,
  ) {
    final status = switch (details.status) {
      PurchaseStatus.pending => StorePurchaseStatus.pending,
      PurchaseStatus.purchased => StorePurchaseStatus.purchased,
      PurchaseStatus.restored => StorePurchaseStatus.restored,
      PurchaseStatus.canceled => StorePurchaseStatus.canceled,
      PurchaseStatus.error => StorePurchaseStatus.error,
    };

    return StorePurchaseUpdate(
      store: store,
      purchaseId: details.purchaseID,
      storeProductId: details.productID,
      verificationData: details.verificationData.serverVerificationData,
      status: status,
      pendingCompletePurchase: details.pendingCompletePurchase,
      errorCode: details.error?.code,
      errorMessage: details.error?.message,
      rawPurchase: details,
    );
  }

  static IapRecurrenceMode _mapRecurrenceMode(RecurrenceMode mode) =>
      switch (mode) {
        RecurrenceMode.finiteRecurring => IapRecurrenceMode.finiteRecurring,
        RecurrenceMode.infiniteRecurring => IapRecurrenceMode.infiniteRecurring,
        RecurrenceMode.nonRecurring => IapRecurrenceMode.nonRecurring,
      };

  static IapPricingPhase? _pickRecurringPhase(List<IapPricingPhase> phases) {
    if (phases.isEmpty) return null;
    for (var i = phases.length - 1; i >= 0; i--) {
      if (phases[i].recurrenceMode == IapRecurrenceMode.infiniteRecurring) {
        return phases[i];
      }
    }
    return phases.last;
  }

  static String _isoPeriodFromSk2(SK2SubscriptionPeriod period) {
    final unit = switch (period.unit) {
      SK2SubscriptionPeriodUnit.day => 'D',
      SK2SubscriptionPeriodUnit.week => 'W',
      SK2SubscriptionPeriodUnit.month => 'M',
      SK2SubscriptionPeriodUnit.year => 'Y',
    };
    return 'P${period.value}$unit';
  }

  static String _isoPeriodFromSk1(SKProductSubscriptionPeriodWrapper period) {
    final unit = switch (period.unit) {
      SKSubscriptionPeriodUnit.day => 'D',
      SKSubscriptionPeriodUnit.week => 'W',
      SKSubscriptionPeriodUnit.month => 'M',
      SKSubscriptionPeriodUnit.year => 'Y',
    };
    return 'P${period.numberOfUnits}$unit';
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
}

class _BundledAndroidDetails {
  const _BundledAndroidDetails(this.primary, this.byOfferToken);
  final ProductDetails primary;
  final Map<String, GooglePlayProductDetails> byOfferToken;
}
