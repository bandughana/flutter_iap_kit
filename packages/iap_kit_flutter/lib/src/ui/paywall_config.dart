import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:iap_kit_core/iap_kit_core.dart';

import '../iap_kit_controller.dart';

/// User-facing benefit highlighted on [IapPaywallView].
@immutable
class IapBenefit {
  /// Creates a paywall benefit item.
  const IapBenefit({
    required this.title,
    this.description,
    this.iconData,
    this.icon,
    this.highlighted = false,
  });

  /// Short headline describing the unlocked capability.
  final String title;

  /// Optional supporting detail explaining the benefit.
  final String? description;

  /// Optional icon font glyph (for example `Icons.*` or `CupertinoIcons.*`).
  final IconData? iconData;

  /// Optional custom widget replacing the default check/sparkle badge.
  final Widget? icon;

  /// Emphasizes this benefit with the paywall theme's highlight tint.
  final bool highlighted;
}

/// Optional UI copy, highlights, and compliance overrides for a catalog plan.
@immutable
class IapPlanDisplayConfig {
  /// Creates per-plan display customization.
  const IapPlanDisplayConfig({
    this.displayName,
    this.subtitle,
    this.badge,
    this.highlights = const [],
    this.fallbackBillingPeriod,
    this.extraTerms,
    this.recommended = false,
  });

  /// Friendly plan title shown instead of raw store title when provided.
  final String? displayName;

  /// Optional concise summary under the title.
  final String? subtitle;

  /// Short promotional pill such as `Best Value` or `Most Popular`.
  final String? badge;

  /// Bullet highlights shown inside this plan's card.
  final List<String> highlights;

  /// ISO 8601 fallback billing period (for example `P1M` or `P1Y`) used when
  /// the underlying store SDK omits duration metadata (such as StoreKit 1 or
  /// Paystack without interval).
  final String? fallbackBillingPeriod;

  /// Additional product-specific terms appended to the disclosure block.
  final String? extraTerms;

  /// Pre-selects this plan when the paywall loads.
  final bool recommended;
}

/// Legal and policy links surfaced in the paywall footer as required by Apple
/// App Store and Google Play subscription guidelines.
@immutable
class IapLegalLinks {
  /// Creates legal links for Terms of Service, Privacy Policy, and/or EULA.
  const IapLegalLinks({
    this.termsOfServiceUrl,
    this.privacyPolicyUrl,
    this.eulaUrl,
    this.termsLabel = 'Terms of Service',
    this.privacyLabel = 'Privacy Policy',
    this.eulaLabel = 'EULA',
    this.onTermsTap,
    this.onPrivacyTap,
    this.onEulaTap,
  });

  /// External URL to your Terms of Service.
  final Uri? termsOfServiceUrl;

  /// External URL to your Privacy Policy.
  final Uri? privacyPolicyUrl;

  /// Optional custom EULA URL.
  final Uri? eulaUrl;

  /// Label displayed for the Terms link.
  final String termsLabel;

  /// Label displayed for the Privacy Policy link.
  final String privacyLabel;

  /// Label displayed for the EULA link.
  final String eulaLabel;

  /// Optional in-app handler overriding URL launch for Terms of Service.
  final VoidCallback? onTermsTap;

  /// Optional in-app handler overriding URL launch for Privacy Policy.
  final VoidCallback? onPrivacyTap;

  /// Optional in-app handler overriding URL launch for EULA.
  final VoidCallback? onEulaTap;

  /// Whether at least one legal link or callback is configured.
  bool get hasAny =>
      termsOfServiceUrl != null ||
      onTermsTap != null ||
      privacyPolicyUrl != null ||
      onPrivacyTap != null ||
      eulaUrl != null ||
      onEulaTap != null;
}

/// How [IapPaywall.show] presents the paywall modal route.
enum IapPaywallPresentation {
  /// Bottom sheet on narrow screens (`< 640px`), centered dialog on wider
  /// desktop/tablet/web viewports.
  adaptive,

  /// Always slide up as a modal bottom sheet.
  bottomSheet,

  /// Always present as a centered modal card.
  dialog,

  /// Full-viewport presentation.
  fullScreen,
}

/// Pure-widgets visual theme for [IapPaywallView] and [IapEntitlementGate].
@immutable
class IapPaywallTheme {
  /// Creates a paywall theme from explicit colors and radii.
  const IapPaywallTheme({
    required this.surfaceColor,
    required this.secondarySurfaceColor,
    required this.textColor,
    required this.mutedTextColor,
    required this.accentColor,
    required this.onAccentColor,
    required this.borderColor,
    required this.badgeBackgroundColor,
    required this.badgeTextColor,
    required this.highlightColor,
    required this.errorColor,
    required this.successColor,
    required this.barrierColor,
    this.borderRadius = 24.0,
    this.cardRadius = 16.0,
    this.buttonRadius = 14.0,
  });

  /// Curated high-contrast light palette.
  factory IapPaywallTheme.light({Color? accentColor}) {
    final accent = accentColor ?? const Color(0xFF1565C0);
    return IapPaywallTheme(
      surfaceColor: const Color(0xFFFFFFFF),
      secondarySurfaceColor: const Color(0xFFF6F8FC),
      textColor: const Color(0xFF0F172A),
      mutedTextColor: const Color(0xFF475569),
      accentColor: accent,
      onAccentColor: const Color(0xFFFFFFFF),
      borderColor: const Color(0xFFE2E8F0),
      badgeBackgroundColor: const Color(0xFFE0F2FE),
      badgeTextColor: const Color(0xFF0369A1),
      highlightColor: const Color(0xFFD97706),
      errorColor: const Color(0xFFB91C1C),
      successColor: const Color(0xFF15803D),
      barrierColor: const Color(0x990F172A),
    );
  }

  /// Curated dark palette.
  factory IapPaywallTheme.dark({Color? accentColor}) {
    final accent = accentColor ?? const Color(0xFF60A5FA);
    return IapPaywallTheme(
      surfaceColor: const Color(0xFF111827),
      secondarySurfaceColor: const Color(0xFF1E293B),
      textColor: const Color(0xFFF8FAFC),
      mutedTextColor: const Color(0xFF94A3B8),
      accentColor: accent,
      onAccentColor: const Color(0xFF0F172A),
      borderColor: const Color(0xFF334155),
      badgeBackgroundColor: const Color(0xFF1E3A8A),
      badgeTextColor: const Color(0xFFBFDBFE),
      highlightColor: const Color(0xFFFBBF24),
      errorColor: const Color(0xFFF87171),
      successColor: const Color(0xFF4ADE80),
      barrierColor: const Color(0xCC020617),
    );
  }

  /// Primary background color of the paywall sheet/card.
  final Color surfaceColor;

  /// Card and callout container background color.
  final Color secondarySurfaceColor;

  /// Primary foreground text color.
  final Color textColor;

  /// Secondary / disclosure copy color.
  final Color mutedTextColor;

  /// Primary CTA and selected border color.
  final Color accentColor;

  /// Foreground color on [accentColor] surfaces.
  final Color onAccentColor;

  /// Subtle divider and card border color.
  final Color borderColor;

  /// Promotional pill background color.
  final Color badgeBackgroundColor;

  /// Promotional pill text color.
  final Color badgeTextColor;

  /// Highlight color for emphasized benefits or savings callouts.
  final Color highlightColor;

  /// Error banner and border tint.
  final Color errorColor;

  /// Active / verified status tint.
  final Color successColor;

  /// Backdrop barrier color behind the modal paywall.
  final Color barrierColor;

  /// Outer sheet/dialog corner radius.
  final double borderRadius;

  /// Plan and disclosure box corner radius.
  final double cardRadius;

  /// Primary CTA button corner radius.
  final double buttonRadius;

  /// Resolves [override] or picks light/dark automatically from platform
  /// brightness.
  static IapPaywallTheme resolve(
    BuildContext context,
    IapPaywallTheme? override,
  ) {
    if (override != null) return override;
    final brightness = MediaQuery.maybePlatformBrightnessOf(context) ??
        PlatformDispatcher.instance.platformBrightness;
    return brightness == Brightness.dark
        ? IapPaywallTheme.dark()
        : IapPaywallTheme.light();
  }

  /// Returns a copy with selectively overridden properties.
  IapPaywallTheme copyWith({
    Color? surfaceColor,
    Color? secondarySurfaceColor,
    Color? textColor,
    Color? mutedTextColor,
    Color? accentColor,
    Color? onAccentColor,
    Color? borderColor,
    Color? badgeBackgroundColor,
    Color? badgeTextColor,
    Color? highlightColor,
    Color? errorColor,
    Color? successColor,
    Color? barrierColor,
    double? borderRadius,
    double? cardRadius,
    double? buttonRadius,
  }) => IapPaywallTheme(
    surfaceColor: surfaceColor ?? this.surfaceColor,
    secondarySurfaceColor:
        secondarySurfaceColor ?? this.secondarySurfaceColor,
    textColor: textColor ?? this.textColor,
    mutedTextColor: mutedTextColor ?? this.mutedTextColor,
    accentColor: accentColor ?? this.accentColor,
    onAccentColor: onAccentColor ?? this.onAccentColor,
    borderColor: borderColor ?? this.borderColor,
    badgeBackgroundColor: badgeBackgroundColor ?? this.badgeBackgroundColor,
    badgeTextColor: badgeTextColor ?? this.badgeTextColor,
    highlightColor: highlightColor ?? this.highlightColor,
    errorColor: errorColor ?? this.errorColor,
    successColor: successColor ?? this.successColor,
    barrierColor: barrierColor ?? this.barrierColor,
    borderRadius: borderRadius ?? this.borderRadius,
    cardRadius: cardRadius ?? this.cardRadius,
    buttonRadius: buttonRadius ?? this.buttonRadius,
  );
}

/// Outcome returned when [IapPaywall.show] closes.
enum IapPaywallStatus {
  /// User completed a purchase that was verified by the server.
  purchased,

  /// Previous purchase was restored and verified by the server.
  restored,

  /// User already held active access (or became active before buying).
  alreadyEntitled,

  /// Purchase or checkout is pending external confirmation.
  pending,

  /// User dismissed the paywall without completing a purchase.
  dismissed,
}

/// Structured result returned by [IapPaywall.show].
@immutable
class IapPaywallResult {
  /// Creates a paywall result.
  const IapPaywallResult({
    required this.status,
    this.entitlements,
    this.productId,
  });

  /// How the paywall session concluded.
  final IapPaywallStatus status;

  /// Latest server entitlement snapshot, when available.
  final EntitlementSnapshot? entitlements;

  /// Catalog product identifier associated with a completed purchase.
  final String? productId;

  /// Whether the user now holds verified access.
  bool get grantedAccess =>
      status == IapPaywallStatus.purchased ||
      status == IapPaywallStatus.restored ||
      status == IapPaywallStatus.alreadyEntitled;
}

/// Custom UI builder allowing apps to reuse [IapPaywall.show] and
/// [IapPaywall.requireEntitlement] with an entirely custom design.
typedef IapPaywallBuilder = Widget Function(
  BuildContext context,
  IapKit iap,
  IapPaywallConfig config,
  void Function(IapPaywallResult result) onClose,
);

/// Declarative configuration describing paywall copy, benefits, per-plan display
/// metadata, legal links, and store-compliance disclosures.
@immutable
class IapPaywallConfig {
  /// Creates a paywall configuration.
  const IapPaywallConfig({
    this.title = 'Unlock Full Access',
    this.subtitle,
    this.headerArtwork,
    this.benefits = const [],
    this.plans = const {},
    this.productIds,
    this.requiredEntitlementId,
    this.legalLinks,
    this.companyOrAppName,
    this.customDisclosureText,
    this.showRestoreButton = true,
    this.showManageSubscriptionButton = true,
    this.allowDismiss = true,
    this.dismissLabel = 'Not now',
    this.ctaLabel,
    this.showSavingsBadge = true,
    this.presentation = IapPaywallPresentation.adaptive,
    this.theme,
    this.customBuilder,
    this.onSignInRequired,
  });

  /// Main headline shown at the top of the paywall.
  final String title;

  /// Supporting value-proposition subtitle.
  final String? subtitle;

  /// Optional custom hero widget rendered above [title].
  final Widget? headerArtwork;

  /// Ordered list of benefits unlocked by subscribing or purchasing.
  final List<IapBenefit> benefits;

  /// Optional UI overrides keyed by `ProductDefinition.id` (recommended flag,
  /// custom plan title, highlights, fallback period, extra terms).
  final Map<String, IapPlanDisplayConfig> plans;

  /// Optional allow-list & display ordering of catalog product IDs shown in
  /// this paywall (useful for dedicated subscription vs coin pack sheets).
  final List<String>? productIds;

  /// Optional entitlement ID checked automatically for auto-completion when
  /// verified/restored or when already active.
  final String? requiredEntitlementId;

  /// Privacy Policy / Terms of Service / EULA links shown in the footer.
  final IapLegalLinks? legalLinks;

  /// App or developer name referenced inside auto-generated store disclosures.
  final String? companyOrAppName;

  /// Additional legal/disclosure paragraph appended under the generated store
  /// renewal and cancellation notice.
  final String? customDisclosureText;

  /// Whether to show a prominent **Restore Purchases** action.
  final bool showRestoreButton;

  /// Whether to show a **Manage Subscription** action when active.
  final bool showManageSubscriptionButton;

  /// Whether users can close or backdrop-dismiss the paywall.
  final bool allowDismiss;

  /// Label for the secondary dismissal text button.
  final String dismissLabel;

  /// Optional static CTA override. When omitted, the CTA dynamically spells out
  /// the selected trial or recurring/one-time price (store compliant).
  final String? ctaLabel;

  /// Whether to compute and show savings badges (for example `Save 25%`) when
  /// multiple subscription periods exist in the same currency.
  final bool showSavingsBadge;

  /// Modal layout mode.
  final IapPaywallPresentation presentation;

  /// Visual theme override. Defaults to automatic light/dark resolution.
  final IapPaywallTheme? theme;

  /// Optional escape hatch supplying an entirely custom paywall widget while
  /// retaining centralized [IapPaywall.show] and [IapPaywall.requireEntitlement].
  final IapPaywallBuilder? customBuilder;

  /// Optional hook invoked when a signed-out user taps the purchase or restore
  /// button. Return `true` if sign-in succeeded and the operation should proceed.
  final Future<bool> Function(BuildContext context)? onSignInRequired;

  /// Returns a copy with selectively replaced fields.
  IapPaywallConfig copyWith({
    String? title,
    String? subtitle,
    Widget? headerArtwork,
    List<IapBenefit>? benefits,
    Map<String, IapPlanDisplayConfig>? plans,
    List<String>? productIds,
    String? requiredEntitlementId,
    IapLegalLinks? legalLinks,
    String? companyOrAppName,
    String? customDisclosureText,
    bool? showRestoreButton,
    bool? showManageSubscriptionButton,
    bool? allowDismiss,
    String? dismissLabel,
    String? ctaLabel,
    bool? showSavingsBadge,
    IapPaywallPresentation? presentation,
    IapPaywallTheme? theme,
    IapPaywallBuilder? customBuilder,
    Future<bool> Function(BuildContext context)? onSignInRequired,
  }) => IapPaywallConfig(
    title: title ?? this.title,
    subtitle: subtitle ?? this.subtitle,
    headerArtwork: headerArtwork ?? this.headerArtwork,
    benefits: benefits ?? this.benefits,
    plans: plans ?? this.plans,
    productIds: productIds ?? this.productIds,
    requiredEntitlementId:
        requiredEntitlementId ?? this.requiredEntitlementId,
    legalLinks: legalLinks ?? this.legalLinks,
    companyOrAppName: companyOrAppName ?? this.companyOrAppName,
    customDisclosureText: customDisclosureText ?? this.customDisclosureText,
    showRestoreButton: showRestoreButton ?? this.showRestoreButton,
    showManageSubscriptionButton:
        showManageSubscriptionButton ?? this.showManageSubscriptionButton,
    allowDismiss: allowDismiss ?? this.allowDismiss,
    dismissLabel: dismissLabel ?? this.dismissLabel,
    ctaLabel: ctaLabel ?? this.ctaLabel,
    showSavingsBadge: showSavingsBadge ?? this.showSavingsBadge,
    presentation: presentation ?? this.presentation,
    theme: theme ?? this.theme,
    customBuilder: customBuilder ?? this.customBuilder,
    onSignInRequired: onSignInRequired ?? this.onSignInRequired,
  );
}
