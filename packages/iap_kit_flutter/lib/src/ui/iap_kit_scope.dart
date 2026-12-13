import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:iap_kit_core/iap_kit_core.dart';

import '../iap_kit_controller.dart';
import 'iap_icons.dart';
import 'iap_paywall.dart';
import 'paywall_config.dart';

/// Inherited provider making [IapKit] (and an optional [defaultPaywallConfig])
/// accessible anywhere below it via `IapKitScope.of(context)` or
/// `IapPaywall.show(context)`.
class IapKitScope extends InheritedWidget {
  /// Exposes [iap] cleanly down the widget tree.
  const IapKitScope({
    super.key,
    required this.iap,
    this.defaultPaywallConfig,
    required super.child,
  });

  /// Active [IapKit] billing controller.
  final IapKit iap;

  /// Optional paywall defaults merged above `iap.defaultPaywallConfig`.
  final IapPaywallConfig? defaultPaywallConfig;

  /// Finds the nearest [IapKitScope], returning `null` if none exists.
  static IapKitScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<IapKitScope>();
  }

  /// Finds the nearest [IapKitScope] and throws a descriptive [FlutterError]
  /// when missing.
  static IapKitScope of(BuildContext context) {
    final scope = maybeOf(context);
    if (scope == null) {
      throw FlutterError.fromParts([
        ErrorSummary('IapKitScope.of() called without an ancestor IapKitScope.'),
        ErrorHint(
          'Wrap your app or screen with IapKitScope(iap: ..., child: ...) '
          'or pass `iap:` explicitly to IapPaywall.show / IapPaywall.requireEntitlement.',
        ),
      ]);
    }
    return scope;
  }

  @override
  bool updateShouldNotify(IapKitScope oldWidget) =>
      !identical(oldWidget.iap, iap) ||
      oldWidget.defaultPaywallConfig != defaultPaywallConfig;
}

/// Declarative widget gate reacting to [IapKit.entitlements].
///
/// Renders [child] when [entitlementId] is active on the server snapshot, or
/// [lockedBuilder] (with a centralized [unlock] callback backed by
/// [IapPaywall.requireEntitlement]) otherwise.
class IapEntitlementGate extends StatelessWidget {
  /// Creates a reactive entitlement gate.
  const IapEntitlementGate({
    super.key,
    required this.entitlementId,
    required this.child,
    this.iap,
    this.paywallConfig,
    this.onUnlocked,
    this.lockedBuilder,
    this.lockedTitle = 'Premium Feature',
    this.lockedDescription = 'Upgrade to unlock full access to this feature.',
    this.unlockButtonLabel = 'Unlock Now',
  });

  /// Catalog entitlement identifier required to render [child].
  final String entitlementId;

  /// Unlocked content displayed once [entitlementId] is active.
  final Widget child;

  /// Optional explicit controller; falls back to [IapKitScope.of].
  final IapKit? iap;

  /// Optional paywall configuration passed to [IapPaywall.requireEntitlement].
  final IapPaywallConfig? paywallConfig;

  /// Callback invoked when the user unlocks access via the paywall.
  final FutureOr<void> Function()? onUnlocked;

  /// Custom locked state builder receiving an [unlock] trigger callback.
  final Widget Function(BuildContext context, Future<bool> Function() unlock)?
  lockedBuilder;

  /// Default card title when [lockedBuilder] is omitted.
  final String lockedTitle;

  /// Default card description when [lockedBuilder] is omitted.
  final String lockedDescription;

  /// Default button text when [lockedBuilder] is omitted.
  final String unlockButtonLabel;

  @override
  Widget build(BuildContext context) {
    final resolvedIap = iap ?? IapKitScope.of(context).iap;
    final resolvedConfig = paywallConfig ??
        IapKitScope.maybeOf(context)?.defaultPaywallConfig ??
        resolvedIap.defaultPaywallConfig;

    return ValueListenableBuilder<EntitlementSnapshot?>(
      valueListenable: resolvedIap.entitlements,
      builder: (context, snapshot, _) {
        if (snapshot?.isActive(entitlementId) ?? false) {
          return child;
        }

        Future<bool> unlock() => IapPaywall.requireEntitlement(
          context,
          entitlementId: entitlementId,
          iap: resolvedIap,
          config: resolvedConfig,
          onGranted: onUnlocked,
        );

        if (lockedBuilder != null) {
          return lockedBuilder!(context, unlock);
        }

        return _DefaultLockedCard(
          title: lockedTitle,
          description: lockedDescription,
          buttonLabel: unlockButtonLabel,
          theme: IapPaywallTheme.resolve(context, resolvedConfig?.theme),
          onUnlock: unlock,
        );
      },
    );
  }
}

class _DefaultLockedCard extends StatelessWidget {
  const _DefaultLockedCard({
    required this.title,
    required this.description,
    required this.buttonLabel,
    required this.theme,
    required this.onUnlock,
  });

  final String title;
  final String description;
  final String buttonLabel;
  final IapPaywallTheme theme;
  final Future<bool> Function() onUnlock;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: theme.secondarySurfaceColor,
        borderRadius: BorderRadius.circular(theme.cardRadius),
        border: Border.all(color: theme.borderColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.accentColor.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: IapVectorIcon(
              IapGlyph.lock,
              size: 22,
              color: theme.accentColor,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: theme.textColor,
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            description,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: theme.mutedTextColor,
              fontSize: 13.5,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          Semantics(
            button: true,
            label: buttonLabel,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => unawaited(onUnlock()),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 11,
                  ),
                  decoration: BoxDecoration(
                    color: theme.accentColor,
                    borderRadius: BorderRadius.circular(theme.buttonRadius),
                  ),
                  child: Text(
                    buttonLabel,
                    style: TextStyle(
                      color: theme.onAccentColor,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
