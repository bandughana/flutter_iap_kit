import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../iap_kit_controller.dart' show IapKit;
import '../models.dart';
import '../paystack_payment_provider.dart' show IapUrlLauncher;
import 'billing_terms.dart';
import 'iap_icons.dart';
import 'iap_kit_scope.dart';
import 'paywall_config.dart';

/// Centralized entry points for presenting store-compliant paywalls and gating
/// paid features across your Flutter app.
///
/// Typical usage mirrors a single global paywall trigger:
/// ```dart
/// final unlocked = await IapPaywall.requireEntitlement(
///   context,
///   entitlementId: 'pro',
///   onGranted: () => openProScreen(),
/// );
/// ```
abstract final class IapPaywall {
  /// Opens the prebuilt (or custom) paywall modal resolved from explicit
  /// [iap]/[config] arguments, the nearest [IapKitScope], or defaults.
  ///
  /// Returns an [IapPaywallResult] describing whether the user purchased,
  /// restored access, was already entitled, remained pending, or dismissed.
  static Future<IapPaywallResult> show(
    BuildContext context, {
    IapKit? iap,
    IapPaywallConfig? config,
    bool useRootNavigator = true,
    IapUrlLauncher? urlLauncher,
  }) async {
    final scope = IapKitScope.maybeOf(context);
    final resolvedIap = iap ?? scope?.iap ?? IapKitScope.of(context).iap;
    final resolvedConfig =
        config ??
        scope?.defaultPaywallConfig ??
        resolvedIap.defaultPaywallConfig ??
        const IapPaywallConfig();
    final theme = IapPaywallTheme.resolve(context, resolvedConfig.theme);

    final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
    final routeResult = await navigator.push<IapPaywallResult>(
      PageRouteBuilder<IapPaywallResult>(
        opaque: false,
        barrierDismissible: resolvedConfig.allowDismiss,
        barrierColor: theme.barrierColor,
        transitionDuration: const Duration(milliseconds: 240),
        reverseTransitionDuration: const Duration(milliseconds: 180),
        pageBuilder: (routeContext, animation, secondaryAnimation) {
          return _PaywallModalShell(
            iap: resolvedIap,
            config: resolvedConfig,
            theme: theme,
            animation: animation,
            urlLauncher: urlLauncher,
          );
        },
      ),
    );

    return routeResult ??
        IapPaywallResult(
          status: IapPaywallStatus.dismissed,
          entitlements: resolvedIap.entitlements.value,
        );
  }

  /// Centralized feature gate ensuring [entitlementId] is active before running
  /// [onGranted].
  ///
  /// 1. If the cached server snapshot already grants [entitlementId], runs
  ///    [onGranted] immediately and returns `true` without showing the modal.
  /// 2. If no snapshot has been loaded yet and [refreshIfUnknown] is `true` while
  ///    signed in, queries `iap.refreshEntitlements()` first.
  /// 3. Otherwise opens [IapPaywall.show] and runs [onGranted] only if
  ///    verified access was granted.
  static Future<bool> requireEntitlement(
    BuildContext context, {
    required String entitlementId,
    FutureOr<void> Function()? onGranted,
    IapKit? iap,
    IapPaywallConfig? config,
    bool refreshIfUnknown = true,
    bool useRootNavigator = true,
    IapUrlLauncher? urlLauncher,
  }) async {
    final scope = IapKitScope.maybeOf(context);
    final resolvedIap = iap ?? scope?.iap ?? IapKitScope.of(context).iap;

    var hasAccess =
        resolvedIap.entitlements.value?.isActive(entitlementId) ?? false;
    if (!hasAccess &&
        resolvedIap.entitlements.value == null &&
        refreshIfUnknown &&
        resolvedIap.isSignedIn) {
      try {
        final refreshed = await resolvedIap.refreshEntitlements();
        hasAccess = refreshed.isActive(entitlementId);
      } catch (_) {
        // Offline or transient error: fall through so paywall can still open.
      }
    }

    if (hasAccess) {
      await onGranted?.call();
      return true;
    }

    if (!context.mounted) return false;

    final baseConfig =
        config ??
        scope?.defaultPaywallConfig ??
        resolvedIap.defaultPaywallConfig ??
        const IapPaywallConfig();
    final effectiveConfig = baseConfig.copyWith(
      requiredEntitlementId: entitlementId,
    );

    final result = await show(
      context,
      iap: resolvedIap,
      config: effectiveConfig,
      useRootNavigator: useRootNavigator,
      urlLauncher: urlLauncher,
    );

    final unlocked =
        result.grantedAccess ||
        (resolvedIap.entitlements.value?.isActive(entitlementId) ?? false);
    if (unlocked) {
      await onGranted?.call();
      return true;
    }
    return false;
  }
}

class _PaywallModalShell extends StatelessWidget {
  const _PaywallModalShell({
    required this.iap,
    required this.config,
    required this.theme,
    required this.animation,
    this.urlLauncher,
  });

  final IapKit iap;
  final IapPaywallConfig config;
  final IapPaywallTheme theme;
  final Animation<double> animation;
  final IapUrlLauncher? urlLauncher;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.sizeOf(context);
    final effectiveMode = switch (config.presentation) {
      IapPaywallPresentation.adaptive =>
        media.width < 640
            ? IapPaywallPresentation.bottomSheet
            : IapPaywallPresentation.dialog,
      final explicit => explicit,
    };

    void closeWithResult(IapPaywallResult result) {
      if (!context.mounted) return;
      final nav = Navigator.of(context);
      if (nav.canPop()) {
        nav.pop(result);
      }
    }

    final Widget content = config.customBuilder != null
        ? config.customBuilder!(context, iap, config, closeWithResult)
        : IapPaywallView(
            iap: iap,
            config: config,
            onClose: closeWithResult,
            isSheet: effectiveMode == IapPaywallPresentation.bottomSheet,
            urlLauncher: urlLauncher,
          );

    final themedContent = DefaultTextStyle(
      style: TextStyle(
        color: theme.textColor,
        fontSize: 14,
        decoration: TextDecoration.none,
        fontWeight: FontWeight.w400,
      ),
      child: content,
    );

    final curved = animation.drive(CurveTween(curve: Curves.easeOutCubic));

    return PopScope(
      canPop: config.allowDismiss,
      child: switch (effectiveMode) {
        IapPaywallPresentation.fullScreen => FadeTransition(
          opacity: curved,
          child: Container(
            color: theme.surfaceColor,
            child: SafeArea(child: themedContent),
          ),
        ),
        IapPaywallPresentation.bottomSheet ||
        IapPaywallPresentation.adaptive => FadeTransition(
          opacity: curved,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.14),
                end: Offset.zero,
              ).animate(curved),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 580,
                  maxHeight: media.height * 0.92,
                ),
                child: Container(
                  width: double.infinity,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: theme.surfaceColor,
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(theme.borderRadius),
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x33000000),
                        blurRadius: 28,
                        offset: Offset(0, -6),
                      ),
                    ],
                  ),
                  child: SafeArea(top: false, child: themedContent),
                ),
              ),
            ),
          ),
        ),
        IapPaywallPresentation.dialog => FadeTransition(
          opacity: curved,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: ScaleTransition(
                scale: Tween<double>(
                  begin: 0.95,
                  end: 1.0,
                ).animate(curved),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 540,
                    maxHeight: media.height * 0.88,
                  ),
                  child: Container(
                    width: double.infinity,
                    clipBehavior: Clip.antiAlias,
                    decoration: BoxDecoration(
                      color: theme.surfaceColor,
                      borderRadius: BorderRadius.circular(theme.borderRadius),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x40000000),
                          blurRadius: 32,
                          offset: Offset(0, 12),
                        ),
                      ],
                    ),
                    child: themedContent,
                  ),
                ),
              ),
            ),
          ),
        ),
      },
    );
  }
}

/// Embeddable, store-compliant paywall widget backed by [IapKit].
///
/// Automatically loads localized prices and periods from the active store,
/// renders clear benefits, surfaces introductory/free-trial terms and dynamic
/// store-specific auto-renewal disclosures, handles Restore Purchases and
/// Manage Subscription flows, and links to Privacy Policy / Terms / EULA.
class IapPaywallView extends StatefulWidget {
  /// Creates a paywall widget.
  const IapPaywallView({
    super.key,
    required this.iap,
    this.config = const IapPaywallConfig(),
    this.onClose,
    this.isSheet = false,
    this.urlLauncher,
  });

  /// Controller executing storefront loading, purchases, and restores.
  final IapKit iap;

  /// Copy, benefits, per-plan display configuration, legal links, and theme.
  final IapPaywallConfig config;

  /// Invoked when the user dismisses or finishes a purchase/restore flow.
  final void Function(IapPaywallResult result)? onClose;

  /// Renders a top drag handle bar when true (bottom sheet presentation).
  final bool isSheet;

  /// Optional override for launching [IapLegalLinks] URLs in tests.
  final IapUrlLauncher? urlLauncher;

  @override
  State<IapPaywallView> createState() => _IapPaywallViewState();
}

class _IapPaywallViewState extends State<IapPaywallView> {
  final TextEditingController _emailController = TextEditingController();
  final FocusNode _emailFocusNode = FocusNode();

  StreamSubscription<IapPurchaseEvent>? _eventSub;
  List<IapProduct> _products = const [];
  String? _selectedProductId;
  String? _selectedOfferId;

  bool _loadingProducts = true;
  bool _busy = false;
  bool _closed = false;
  String? _loadError;
  String? _bannerMessage;
  bool _bannerIsError = false;
  bool _bannerIsSuccess = false;

  @override
  void initState() {
    super.initState();
    final initialEmail = widget.iap.currentUserEmail;
    if (initialEmail != null && initialEmail.isNotEmpty) {
      _emailController.text = initialEmail;
    }
    _eventSub = widget.iap.events.listen(_onPurchaseEvent);
    unawaited(_loadProducts());
  }

  @override
  void dispose() {
    unawaited(_eventSub?.cancel());
    _emailController.dispose();
    _emailFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadProducts() async {
    setState(() {
      _loadingProducts = true;
      _loadError = null;
    });
    try {
      final loaded = await widget.iap.loadProducts();
      if (!mounted) return;
      final filtered = _orderProducts(loaded, widget.config.productIds);
      final initial = _pickInitialProduct(filtered, widget.config.plans);
      setState(() {
        _products = filtered;
        _selectedProductId = initial?.id;
        _selectedOfferId = _pickDefaultOffer(initial)?.id;
        _loadingProducts = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingProducts = false;
        _loadError = _friendlyError(e);
      });
    }
  }

  static List<IapProduct> _orderProducts(
    List<IapProduct> loaded,
    List<String>? allowOrder,
  ) {
    if (allowOrder == null || allowOrder.isEmpty) {
      return loaded;
    }
    final byId = {for (final p in loaded) p.id: p};
    return [
      for (final id in allowOrder)
        if (byId[id] != null) byId[id]!,
    ];
  }

  static IapProduct? _pickInitialProduct(
    List<IapProduct> products,
    Map<String, IapPlanDisplayConfig> plans,
  ) {
    if (products.isEmpty) return null;
    for (final p in products) {
      if (plans[p.id]?.recommended ?? false) {
        return p;
      }
    }
    return products.first;
  }

  IapProduct? get _selectedProduct {
    if (_products.isEmpty) return null;
    for (final p in _products) {
      if (p.id == _selectedProductId) return p;
    }
    return _products.first;
  }

  IapSubscriptionOffer? _pickDefaultOffer(IapProduct? product) {
    if (product == null || product.offers.isEmpty) return null;
    for (final offer in product.offers) {
      if (offer.introductoryPhases.isNotEmpty) return offer;
    }
    return product.offers.first;
  }

  IapSubscriptionOffer? _selectedOfferFor(IapProduct product) {
    if (product.offers.isEmpty) return null;
    for (final offer in product.offers) {
      if (offer.id == _selectedOfferId) return offer;
    }
    return _pickDefaultOffer(product);
  }

  void _onPurchaseEvent(IapPurchaseEvent event) {
    if (!mounted || _closed) return;
    switch (event) {
      case IapCheckoutLaunched():
        setState(() {
          _setBanner(
            'Complete payment in your browser. Access unlocks automatically once confirmed.',
          );
        });
      case IapPurchasePending():
        setState(() {
          _busy = false;
          _setBanner('Your purchase is pending confirmation.');
        });
      case IapPurchaseVerified(:final entitlements, :final productId, :final isRestore):
        final reqId = widget.config.requiredEntitlementId;
        final satisfiesRequirement =
            reqId == null || entitlements.isActive(reqId);
        if (satisfiesRequirement) {
          _finish(
            IapPaywallResult(
              status: isRestore
                  ? IapPaywallStatus.restored
                  : IapPaywallStatus.purchased,
              entitlements: entitlements,
              productId: productId,
            ),
          );
        } else {
          setState(() {
            _busy = false;
            _setBanner(
              'Purchase verified and applied to your account.',
              isSuccess: true,
            );
          });
        }
      case IapPurchaseOwnedByAnotherUser():
        setState(() {
          _busy = false;
          _setBanner(
            'This purchase is already linked to another account.',
            isError: true,
          );
        });
      case IapPurchaseRejected(:final errorCode):
        setState(() {
          _busy = false;
          _setBanner(
            _friendlyMessageForCode(errorCode),
            isError: true,
          );
        });
      case IapPurchaseCanceled():
        setState(() {
          _busy = false;
          _bannerMessage = null;
          _bannerIsError = false;
          _bannerIsSuccess = false;
        });
      case IapPurchaseError(:final error):
        setState(() {
          _busy = false;
          _setBanner(_friendlyError(error), isError: true);
        });
    }
  }

  void _setBanner(
    String message, {
    bool isError = false,
    bool isSuccess = false,
  }) {
    _bannerMessage = message;
    _bannerIsError = isError;
    _bannerIsSuccess = isSuccess;
  }

  void _finish(IapPaywallResult result) {
    if (_closed) return;
    _closed = true;
    widget.onClose?.call(result);
  }

  Future<bool> _ensureSignedIn() async {
    if (widget.iap.isSignedIn) return true;
    final hook = widget.config.onSignInRequired;
    if (hook != null) {
      final signedIn = await hook(context);
      if (signedIn && widget.iap.isSignedIn) return true;
    }
    if (mounted) {
      setState(() {
        _setBanner(
          'Please sign in to your account before continuing.',
          isError: true,
        );
      });
    }
    return false;
  }

  bool _needsPaystackEmail(IapProduct? product) {
    if (product == null || product.store != IapStore.paystack) return false;
    final existing = widget.iap.currentUserEmail?.trim();
    return existing == null || existing.isEmpty;
  }

  Future<void> _onBuyPressed() async {
    final product = _selectedProduct;
    if (_busy || product == null) return;

    if (!await _ensureSignedIn()) return;

    String? email;
    if (product.store == IapStore.paystack) {
      final typed = _emailController.text.trim();
      final provided = widget.iap.currentUserEmail?.trim();
      email = typed.isNotEmpty ? typed : provided;
      if (email == null ||
          email.isEmpty ||
          !email.contains('@') ||
          !email.contains('.')) {
        setState(() {
          _setBanner(
            'Enter a valid email address for your receipt.',
            isError: true,
          );
        });
        _emailFocusNode.requestFocus();
        return;
      }
    }

    setState(() {
      _busy = true;
      _bannerMessage = null;
      _bannerIsError = false;
      _bannerIsSuccess = false;
    });

    try {
      final offer = _selectedOfferFor(product);
      final result = await widget.iap.buy(
        product,
        offerId: offer?.id,
        email: email,
      );
      if (!mounted || _closed) return;

      if (result != null) {
        switch (result.outcome) {
          case VerificationOutcome.verified:
            final reqId = widget.config.requiredEntitlementId;
            if (reqId == null || result.entitlements.isActive(reqId)) {
              _finish(
                IapPaywallResult(
                  status: IapPaywallStatus.purchased,
                  entitlements: result.entitlements,
                  productId: result.productId ?? product.id,
                ),
              );
              return;
            }
          case VerificationOutcome.pending:
            setState(() {
              _busy = false;
              _setBanner(
                'Payment is awaiting confirmation. Pull down or reopen to refresh.',
              );
            });
            return;
          case VerificationOutcome.ownedByAnotherUser:
            setState(() {
              _busy = false;
              _setBanner(
                'This purchase is already linked to another account.',
                isError: true,
              );
            });
            return;
          case VerificationOutcome.rejected:
            setState(() {
              _busy = false;
              _setBanner(
                _friendlyMessageForCode(result.errorCode),
                isError: true,
              );
            });
            return;
        }
      }
    } catch (e) {
      if (!mounted || _closed) return;
      setState(() {
        _busy = false;
        _setBanner(_friendlyError(e), isError: true);
      });
    }
  }

  Future<void> _onRestorePressed() async {
    if (_busy) return;
    if (!await _ensureSignedIn()) return;

    setState(() {
      _busy = true;
      _bannerMessage = null;
      _bannerIsError = false;
      _bannerIsSuccess = false;
    });

    try {
      await widget.iap.restorePurchases();
      if (!mounted || _closed) return;
      final snap = widget.iap.entitlements.value;
      final reqId = widget.config.requiredEntitlementId;
      final restoredTarget =
          reqId != null && (snap?.isActive(reqId) ?? false);
      if (restoredTarget) {
        _finish(
          IapPaywallResult(
            status: IapPaywallStatus.restored,
            entitlements: snap,
          ),
        );
        return;
      }
      setState(() {
        _busy = false;
        if (widget.iap.usesNativeStore) {
          _setBanner(
            'Checking store purchases… Any active subscriptions will unlock automatically.',
          );
        } else if (snap?.activeEntitlementIds.isNotEmpty ?? false) {
          _setBanner('Active entitlements refreshed.', isSuccess: true);
        } else {
          _setBanner('No active purchases found to restore.');
        }
      });
    } catch (e) {
      if (!mounted || _closed) return;
      setState(() {
        _busy = false;
        _setBanner(_friendlyError(e), isError: true);
      });
    }
  }

  Future<void> _onManagePressed() async {
    try {
      final productId =
          _selectedProduct?.id ?? _firstActiveSubscriptionProductId();
      await widget.iap.manageSubscriptions(productId: productId);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _setBanner(_friendlyError(e), isError: true);
      });
    }
  }

  String? _firstActiveSubscriptionProductId() {
    final snap = widget.iap.entitlements.value;
    if (snap == null) return null;
    for (final e in snap.entitlements) {
      if (e.isActive && !e.isLifetime) return e.productId;
    }
    return null;
  }

  Future<void> _openLegalLink(Uri? url, VoidCallback? callback) async {
    if (callback != null) {
      callback();
      return;
    }
    if (url == null) return;
    final launcher = widget.urlLauncher ?? _defaultLaunchUrl;
    await launcher(url, mode: LaunchMode.externalApplication);
  }

  static Future<bool> _defaultLaunchUrl(
    Uri url, {
    LaunchMode mode = LaunchMode.platformDefault,
    String? webOnlyWindowName,
  }) => launchUrl(url, mode: mode, webOnlyWindowName: webOnlyWindowName);

  static String _friendlyError(Object error) {
    if (error is IapApiError) {
      return _friendlyMessageForCode(error.code);
    }
    if (error is TimeoutException) {
      return 'The request timed out. Please check your connection and try again.';
    }
    return 'Something went wrong. Please try again.';
  }

  static String _friendlyMessageForCode(String? code) {
    return switch (code) {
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
      'already_owned' => 'You already have an active plan for this item.',
      _ => 'Something went wrong. Please try again.',
    };
  }

  IapProduct? _findBaselineSubscription() {
    IapProduct? shortest;
    double? shortestDays;
    for (final p in _products) {
      if (p.type != ProductType.subscription) continue;
      final period = p.billingPeriod ??
          widget.config.plans[p.id]?.fallbackBillingPeriod;
      final days = IapBillingPeriodFormatter.approximateDays(period);
      if (days == null) continue;
      if (shortestDays == null || days < shortestDays) {
        shortestDays = days;
        shortest = p;
      }
    }
    return shortest;
  }

  String _buildCtaLabel(IapProduct? product) {
    if (widget.config.ctaLabel != null && widget.config.ctaLabel!.isNotEmpty) {
      return widget.config.ctaLabel!;
    }
    if (product == null) return 'Continue';

    final offer = _selectedOfferFor(product);
    final planCfg = widget.config.plans[product.id];
    final effectivePeriod = offer?.recurringBillingPeriod ??
        product.billingPeriod ??
        planCfg?.fallbackBillingPeriod;
    final recurringPrice = offer?.recurringPrice ?? product.price;
    final suffix = IapBillingPeriodFormatter.perPeriodSuffix(effectivePeriod);
    final phases = (offer != null && offer.introductoryPhases.isNotEmpty)
        ? offer.introductoryPhases
        : product.introductoryPhases;

    if (product.type == ProductType.subscription) {
      if (phases.isNotEmpty && phases.first.isFreeTrial) {
        final adj = IapBillingPeriodFormatter.periodAdjective(
          phases.first.billingPeriod,
          cycles: phases.first.billingCycleCount > 0
              ? phases.first.billingCycleCount
              : 1,
        );
        final trialPhrase =
            adj != null ? '$adj Free Trial' : 'Start Free Trial';
        return recurringPrice.isNotEmpty
            ? '$trialPhrase · Then $recurringPrice$suffix'
            : trialPhrase;
      }
      return recurringPrice.isNotEmpty
          ? 'Subscribe for $recurringPrice$suffix'
          : 'Subscribe';
    }

    if (product.type == ProductType.consumable) {
      return recurringPrice.isNotEmpty ? 'Buy for $recurringPrice' : 'Buy Credits';
    }
    return recurringPrice.isNotEmpty ? 'Unlock for $recurringPrice' : 'Unlock';
  }

  @override
  Widget build(BuildContext context) {
    final theme = IapPaywallTheme.resolve(context, widget.config.theme);
    final selected = _selectedProduct;
    final selectedOffer = selected == null ? null : _selectedOfferFor(selected);
    final baselineSub =
        widget.config.showSavingsBadge ? _findBaselineSubscription() : null;

    Widget buildScrollableBody() => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(theme),
        if (widget.config.benefits.isNotEmpty) ...[
          const SizedBox(height: 16),
          _buildBenefits(theme),
        ],
        const SizedBox(height: 16),
        _buildProductsSection(theme, baselineSub),
        if (_needsPaystackEmail(selected)) ...[
          const SizedBox(height: 14),
          _buildEmailField(theme),
        ],
        if (selected != null) ...[
          const SizedBox(height: 14),
          _buildDisclosureBox(theme, selected, selectedOffer),
        ],
      ],
    );

    Widget buildActionBar() => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_bannerMessage != null) ...[
          _buildBanner(theme),
          const SizedBox(height: 10),
        ],
        _buildPrimaryCta(theme, selected),
        const SizedBox(height: 10),
        _buildFooter(theme),
      ],
    );

    return Container(
      color: theme.surfaceColor,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (!constraints.hasBoundedHeight) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  buildScrollableBody(),
                  const SizedBox(height: 16),
                  buildActionBar(),
                ],
              ),
            );
          }

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                  child: buildScrollableBody(),
                ),
              ),
              Container(
                decoration: BoxDecoration(
                  color: theme.surfaceColor,
                  border: Border(top: BorderSide(color: theme.borderColor)),
                ),
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                child: buildActionBar(),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHeader(IapPaywallTheme theme) {
    final reqId = widget.config.requiredEntitlementId;
    return ValueListenableBuilder<EntitlementSnapshot?>(
      valueListenable: widget.iap.entitlements,
      builder: (context, snapshot, _) {
        final alreadyActive =
            reqId != null && (snapshot?.isActive(reqId) ?? false);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.isSheet) ...[
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: theme.borderColor,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ],
            Row(
              children: [
                if (widget.config.headerArtwork != null)
                  widget.config.headerArtwork!
                else
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Center(
                      child: IapVectorIcon(
                        IapGlyph.sparkle,
                        size: 20,
                        color: theme.accentColor,
                      ),
                    ),
                  ),
                const Spacer(),
                if (alreadyActive)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    margin: const EdgeInsets.only(right: 8),
                    decoration: BoxDecoration(
                      color: theme.successColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IapVectorIcon(
                          IapGlyph.check,
                          size: 13,
                          color: theme.successColor,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Active',
                          style: TextStyle(
                            color: theme.successColor,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (widget.config.allowDismiss)
                  Semantics(
                    button: true,
                    label: 'Close',
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _busy
                            ? null
                            : () => _finish(
                                IapPaywallResult(
                                  status: alreadyActive
                                      ? IapPaywallStatus.alreadyEntitled
                                      : IapPaywallStatus.dismissed,
                                  entitlements: snapshot,
                                ),
                              ),
                        child: Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: theme.secondarySurfaceColor,
                            shape: BoxShape.circle,
                            border: Border.all(color: theme.borderColor),
                          ),
                          child: Center(
                            child: IapVectorIcon(
                              IapGlyph.close,
                              size: 16,
                              color: theme.mutedTextColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Text(
              widget.config.title,
              style: TextStyle(
                color: theme.textColor,
                fontSize: 23,
                fontWeight: FontWeight.w800,
                height: 1.2,
              ),
            ),
            if (widget.config.subtitle != null &&
                widget.config.subtitle!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                widget.config.subtitle!,
                style: TextStyle(
                  color: theme.mutedTextColor,
                  fontSize: 14.5,
                  height: 1.45,
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildBenefits(IapPaywallTheme theme) {
    return Container(
      padding: const EdgeInsets.all(0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < widget.config.benefits.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _buildBenefitRow(theme, widget.config.benefits[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildBenefitRow(IapPaywallTheme theme, IapBenefit benefit) {
    final tint = benefit.highlighted ? theme.highlightColor : theme.accentColor;
    final Widget iconWidget =
        benefit.icon ??
        (benefit.iconData != null
            ? Icon(benefit.iconData, size: 17, color: tint)
            : IapVectorIcon(
                benefit.highlighted ? IapGlyph.sparkle : IapGlyph.check,
                size: 16,
                color: tint,
              ));

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: tint.withValues(alpha: 0.14),
            shape: BoxShape.circle,
          ),
          child: Center(child: iconWidget),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                benefit.title,
                style: TextStyle(
                  color: theme.textColor,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (benefit.description != null &&
                  benefit.description!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  benefit.description!,
                  style: TextStyle(
                    color: theme.mutedTextColor,
                    fontSize: 13,
                    height: 1.35,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProductsSection(
    IapPaywallTheme theme,
    IapProduct? baselineSub,
  ) {
    if (_loadingProducts) {
      return Container(
        padding: const EdgeInsets.symmetric(vertical: 28),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            IapLoadingSpinner(size: 24, color: theme.accentColor),
            const SizedBox(height: 10),
            Text(
              'Loading plans and local pricing…',
              style: TextStyle(color: theme.mutedTextColor, fontSize: 13),
            ),
          ],
        ),
      );
    }

    if (_loadError != null) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: theme.errorColor.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(theme.cardRadius),
          border: Border.all(color: theme.errorColor.withValues(alpha: 0.4)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Unable to load store plans',
              style: TextStyle(color: theme.errorColor, fontSize: 13),
            ),
            const SizedBox(height: 8),
            _TextActionButton(
              label: 'Retry',
              color: theme.accentColor,
              onTap: _loadProducts,
            ),
          ],
        ),
      );
    }

    if (_products.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: theme.secondarySurfaceColor,
          borderRadius: BorderRadius.circular(theme.cardRadius),
          border: Border.all(color: theme.borderColor),
        ),
        child: Text(
          'No purchase plans are currently available on this platform.',
          style: TextStyle(color: theme.mutedTextColor, fontSize: 13.5),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'CHOOSE YOUR PLAN',
          style: TextStyle(
            color: theme.mutedTextColor,
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
          ),
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < _products.length; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          _buildPlanCard(theme, _products[i], baselineSub),
        ],
      ],
    );
  }

  Widget _buildPlanCard(
    IapPaywallTheme theme,
    IapProduct product,
    IapProduct? baselineSub,
  ) {
    final isSelected = product.id == _selectedProduct?.id;
    final cfg = widget.config.plans[product.id];
    final offer = isSelected
        ? _selectedOfferFor(product)
        : _pickDefaultOffer(product);
    final effectivePeriod = offer?.recurringBillingPeriod ??
        product.billingPeriod ??
        cfg?.fallbackBillingPeriod;
    final recurringPrice = offer?.recurringPrice ?? product.price;
    final suffix = product.type == ProductType.subscription
        ? IapBillingPeriodFormatter.perPeriodSuffix(effectivePeriod)
        : '';

    final cycleSummary = switch (product.type) {
      ProductType.subscription =>
        IapBillingPeriodFormatter.billingCycleSummary(effectivePeriod) ??
            'Auto-renewing subscription',
      ProductType.nonConsumable => 'One-time purchase · Lifetime access',
      ProductType.consumable =>
        product.definition.credits != null
            ? 'One-time · ${product.definition.credits!.amount} '
                '${product.definition.credits!.currency}'
            : 'One-time consumable pack',
    };

    final phases = (offer != null && offer.introductoryPhases.isNotEmpty)
        ? offer.introductoryPhases
        : product.introductoryPhases;
    final introSummary = IapBillingPeriodFormatter.introOfferSummary(
      phases,
      recurringPrice: recurringPrice,
      recurringPeriod: effectivePeriod,
    );

    String? savingsLabel;
    if (baselineSub != null && baselineSub.id != product.id) {
      final baselinePeriod = baselineSub.billingPeriod ??
          widget.config.plans[baselineSub.id]?.fallbackBillingPeriod;
      final pct = IapBillingPeriodFormatter.savingsPercent(
        plan: product,
        baseline: baselineSub,
        planPeriodOverride: effectivePeriod,
        baselinePeriodOverride: baselinePeriod,
      );
      if (pct != null) {
        savingsLabel = 'Save $pct%';
      }
    }

    final badgeText = cfg?.badge ?? savingsLabel;
    final planTitle = cfg?.displayName ?? product.title;
    final subtitle = cfg?.subtitle ??
        (product.description.isNotEmpty ? product.description : null);

    return Semantics(
      selected: isSelected,
      button: true,
      label: '$planTitle $recurringPrice$suffix',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _busy
              ? null
              : () => setState(() {
                  _selectedProductId = product.id;
                  _selectedOfferId = _pickDefaultOffer(product)?.id;
                }),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: isSelected
                  ? theme.accentColor.withValues(alpha: 0.06)
                  : theme.surfaceColor,
              borderRadius: BorderRadius.circular(theme.cardRadius),
              border: Border.all(
                color: isSelected ? theme.accentColor : theme.borderColor,
                width: isSelected ? 2 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 20,
                      height: 20,
                      margin: const EdgeInsets.only(top: 2),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: isSelected ? theme.accentColor : null,
                        border: Border.all(
                          color: isSelected
                              ? theme.accentColor
                              : theme.mutedTextColor.withValues(alpha: 0.5),
                          width: 1.8,
                        ),
                      ),
                      child: isSelected
                          ? Center(
                              child: IapVectorIcon(
                                IapGlyph.check,
                                size: 12,
                                color: theme.onAccentColor,
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                planTitle,
                                style: TextStyle(
                                  color: theme.textColor,
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (badgeText != null)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: theme.badgeBackgroundColor,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    badgeText,
                                    style: TextStyle(
                                      color: theme.badgeTextColor,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            subtitle != null && subtitle.isNotEmpty
                                ? '$cycleSummary · $subtitle'
                                : cycleSummary,
                            style: TextStyle(
                              color: theme.mutedTextColor,
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          recurringPrice,
                          style: TextStyle(
                            color: theme.textColor,
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        if (suffix.isNotEmpty)
                          Text(
                            suffix.trim(),
                            style: TextStyle(
                              color: theme.mutedTextColor,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                if (introSummary != null) ...[
                  const SizedBox(height: 9),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: theme.highlightColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      introSummary,
                      style: TextStyle(
                        color: theme.highlightColor,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
                if (isSelected && _shouldShowOfferChips(product)) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final o in product.offers)
                        _OfferChip(
                          label: _offerChipLabel(o),
                          selected: o.id == offer?.id,
                          theme: theme,
                          onTap: _busy
                              ? null
                              : () => setState(() => _selectedOfferId = o.id),
                        ),
                    ],
                  ),
                ],
                if (isSelected && (cfg?.highlights.isNotEmpty ?? false)) ...[
                  const SizedBox(height: 10),
                  for (final line in cfg!.highlights)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(
                        children: [
                          IapVectorIcon(
                            IapGlyph.check,
                            size: 13,
                            color: theme.successColor,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              line,
                              style: TextStyle(
                                color: theme.textColor,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static bool _shouldShowOfferChips(IapProduct product) {
    if (product.offers.length <= 1) return false;
    final distinctBasePlans = {
      for (final o in product.offers)
        if (o.basePlanId != null && o.basePlanId!.isNotEmpty) o.basePlanId!,
    };
    final promoOffersCount =
        product.offers.where((o) => o.introductoryPhases.isNotEmpty).length;
    return distinctBasePlans.length > 1 || promoOffersCount > 1;
  }

  static String _offerChipLabel(IapSubscriptionOffer offer) {
    final intro = IapBillingPeriodFormatter.introOfferSummary(
      offer.introductoryPhases,
      recurringPrice: offer.recurringPrice,
      recurringPeriod: offer.recurringBillingPeriod,
    );
    if (intro != null) return intro;
    final tag = offer.offerId ?? offer.basePlanId;
    final suffix = IapBillingPeriodFormatter.perPeriodSuffix(
      offer.recurringBillingPeriod,
    );
    if (tag != null && tag.isNotEmpty) {
      return '$tag (${offer.recurringPrice}$suffix)';
    }
    return '${offer.recurringPrice}$suffix';
  }

  Widget _buildEmailField(IapPaywallTheme theme) {
    return GestureDetector(
      onTap: () => _emailFocusNode.requestFocus(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Receipt Email',
            style: TextStyle(
              color: theme.textColor,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              color: theme.secondarySurfaceColor,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.borderColor),
            ),
            child: AnimatedBuilder(
              animation: _emailController,
              builder: (context, _) {
                return Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    if (_emailController.text.isEmpty)
                      Text(
                        'you@example.com',
                        style: TextStyle(
                          color: theme.mutedTextColor.withValues(alpha: 0.7),
                          fontSize: 14.5,
                        ),
                      ),
                    EditableText(
                      controller: _emailController,
                      focusNode: _emailFocusNode,
                      style: TextStyle(color: theme.textColor, fontSize: 14.5),
                      cursorColor: theme.accentColor,
                      backgroundCursorColor: theme.mutedTextColor,
                      keyboardType: TextInputType.emailAddress,
                      autocorrect: false,
                      selectionColor: theme.accentColor.withValues(alpha: 0.25),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBanner(IapPaywallTheme theme) {
    final color = _bannerIsError
        ? theme.errorColor
        : _bannerIsSuccess
        ? theme.successColor
        : theme.accentColor;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: IapVectorIcon(
              _bannerIsError
                  ? IapGlyph.warning
                  : _bannerIsSuccess
                  ? IapGlyph.check
                  : IapGlyph.shield,
              size: 16,
              color: color,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 84),
              child: SingleChildScrollView(
                child: Text(
                  _bannerMessage!,
                  style: TextStyle(
                    color: color,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrimaryCta(IapPaywallTheme theme, IapProduct? selected) {
    final enabled = !_busy && !_loadingProducts && selected != null;
    final label = _buildCtaLabel(selected);

    return Semantics(
      button: true,
      enabled: enabled,
      label: label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? _onBuyPressed : null,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 140),
            opacity: enabled || _busy ? 1.0 : 0.45,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 18),
              decoration: BoxDecoration(
                color: theme.accentColor,
                borderRadius: BorderRadius.circular(theme.buttonRadius),
              ),
              alignment: Alignment.center,
              child: _busy
                  ? IapLoadingSpinner(size: 20, color: theme.onAccentColor)
                  : Text(
                      label,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: theme.onAccentColor,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDisclosureBox(
    IapPaywallTheme theme,
    IapProduct product,
    IapSubscriptionOffer? offer,
  ) {
    final disclosure = IapBillingTermsBuilder.disclosureFor(
      product: product,
      offer: offer,
      planConfig: widget.config.plans[product.id],
      appName: widget.config.companyOrAppName,
      customDisclosure: widget.config.customDisclosureText,
    );

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.secondarySurfaceColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.borderColor),
      ),
      child: Text(
        disclosure,
        style: TextStyle(
          color: theme.mutedTextColor,
          fontSize: 11.5,
          height: 1.45,
        ),
      ),
    );
  }

  Widget _buildFooter(IapPaywallTheme theme) {
    final legal = widget.config.legalLinks;
    final snapshot = widget.iap.entitlements.value;
    final hasActiveSubscription =
        snapshot?.entitlements.any((e) => e.isActive && !e.isLifetime) ?? false;

    return Column(
      children: [
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 14,
          runSpacing: 6,
          children: [
            if (widget.config.showRestoreButton)
              _TextActionButton(
                label: 'Restore Purchases',
                color: theme.accentColor,
                onTap: _busy ? null : _onRestorePressed,
              ),
            if (widget.config.showManageSubscriptionButton &&
                hasActiveSubscription)
              _TextActionButton(
                label: 'Manage Subscription',
                color: theme.accentColor,
                onTap: _busy ? null : _onManagePressed,
              ),
            if (legal?.termsOfServiceUrl != null || legal?.onTermsTap != null)
              _TextActionButton(
                label: legal!.termsLabel,
                color: theme.mutedTextColor,
                onTap: () => unawaited(
                  _openLegalLink(legal.termsOfServiceUrl, legal.onTermsTap),
                ),
              ),
            if (legal?.privacyPolicyUrl != null || legal?.onPrivacyTap != null)
              _TextActionButton(
                label: legal!.privacyLabel,
                color: theme.mutedTextColor,
                onTap: () => unawaited(
                  _openLegalLink(legal.privacyPolicyUrl, legal.onPrivacyTap),
                ),
              ),
            if (legal?.eulaUrl != null || legal?.onEulaTap != null)
              _TextActionButton(
                label: legal!.eulaLabel,
                color: theme.mutedTextColor,
                onTap: () =>
                    unawaited(_openLegalLink(legal.eulaUrl, legal.onEulaTap)),
              ),
          ],
        ),
        if (widget.config.allowDismiss) ...[
          const SizedBox(height: 8),
          _TextActionButton(
            label: widget.config.dismissLabel,
            color: theme.mutedTextColor,
            onTap: _busy
                ? null
                : () => _finish(
                    IapPaywallResult(
                      status: IapPaywallStatus.dismissed,
                      entitlements: widget.iap.entitlements.value,
                    ),
                  ),
          ),
        ],
      ],
    );
  }
}

class _OfferChip extends StatelessWidget {
  const _OfferChip({
    required this.label,
    required this.selected,
    required this.theme,
    this.onTap,
  });

  final String label;
  final bool selected;
  final IapPaywallTheme theme;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: selected
                ? theme.accentColor.withValues(alpha: 0.14)
                : theme.secondarySurfaceColor,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected ? theme.accentColor : theme.borderColor,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? theme.accentColor : theme.mutedTextColor,
              fontSize: 12,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _TextActionButton extends StatelessWidget {
  const _TextActionButton({
    required this.label,
    required this.color,
    this.onTap,
  });

  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      enabled: onTap != null,
      label: label,
      child: MouseRegion(
        cursor: onTap != null
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Text(
              label,
              style: TextStyle(
                color: onTap == null ? color.withValues(alpha: 0.45) : color,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
