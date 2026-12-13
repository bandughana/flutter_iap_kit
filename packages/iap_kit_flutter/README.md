# iap_kit_flutter

Store-compliant Flutter client library for **Apple App Store (StoreKit 2)**, **Google Play Billing**, and pluggable Web/Desktop checkouts (**Paystack**).

## Features

- **Server-authoritative entitlements**: Client exposes read-only `ValueListenable<EntitlementSnapshot?> entitlements` and real-time `Stream<IapPurchaseEvent> events` updated solely from server responses.
- **Store-compliant Paywall UI & centralized triggers**: Pure-Widgets (`package:flutter/widgets.dart`) UI layer (`IapPaywall`, `IapPaywallView`, `IapKitScope`, `IapEntitlementGate`) displaying plan benefits, billing cycles, free-trial/intro phases, savings badges, Restore & Manage Subscription actions, Privacy Policy / Terms / EULA links, and dynamic App Store / Google Play / Paystack renewal disclosures.
- **Account binding (`AccountToken`)**: Automatically attaches deterministic RFC 4122 UUIDv5 `applicationUserName` / `obfuscatedAccountId` on every native purchase and restore.
- **Strict transaction completion**:
  - `autoConsume: false` on Android consumables (the backend consumes after crediting the coin ledger via Play Developer API).
  - Never calls `completePurchase` on pending store states, pending server verifications, or exhausted transient network errors.
  - Completes native transactions only when `VerifyPurchaseResponse.finishTransaction == true` (or on failed/canceled store states when `pendingCompletePurchase == true`).
  - Queues unverified purchases that arrive while signed out and drains them when `onUserChanged(newUserId)` is called.
- **Pluggable Web/Desktop providers**: Ships with `PaystackPaymentProvider` supporting `sameTab` redirects (`handleLaunchUri`), `newTab`, and `externalBrowser` polling with automatic wake-up on `AppLifecycleState.resumed`.
- **Zero `dart:io` imports**: Compiles cleanly across Android, iOS, macOS, Web, Windows, and Linux.

## Quick Start

```dart
final catalog = ProductCatalog([
  const ProductDefinition(
    id: 'pro_monthly',
    type: ProductType.subscription,
    entitlements: {'pro'},
    appStoreProductId: 'com.example.pro.monthly',
    googlePlayProductId: 'pro_monthly',
    paystack: PaystackProductConfig.subscription(planCode: 'PLN_pro_monthly'),
  ),
]);

final backend = HttpIapBackend(
  baseUri: Uri.parse('https://api.example.com/iap'),
  authTokenProvider: () => authService.getIdToken(),
);

final iap = IapKit(
  catalog: catalog,
  backend: backend,
  userIdProvider: () => authService.currentUserId,
  userEmailProvider: () => authService.currentUserEmail,
  paymentProviders: [
    PaystackPaymentProvider(
      backend: backend,
      defaultEmailProvider: () => authService.currentUserEmail,
      callbackUrl: 'https://app.example.com/billing/callback',
    ),
  ],
);

await iap.initialize();
final products = await iap.loadProducts();
```

## Store-Compliant Paywall UI & Centralized Triggers

Every integrating app can centralize paywall presentation and feature gating using `IapKitScope`, `IapPaywall.requireEntitlement`, `IapPaywall.show`, and `IapEntitlementGate`:

```dart
final paywallConfig = IapPaywallConfig(
  title: 'Upgrade to Pro',
  subtitle: 'Unlimited offline access, cloud sync, and priority support.',
  companyOrAppName: 'Example App',
  benefits: const [
    IapBenefit(title: 'Offline Mode', description: 'Work seamlessly without connectivity.'),
    IapBenefit(title: 'Cloud Sync', highlighted: true),
  ],
  plans: const {
    'pro_monthly': IapPlanDisplayConfig(
      recommended: true,
      highlights: ['Flexible monthly billing'],
    ),
    'pro_yearly': IapPlanDisplayConfig(
      highlights: ['Cancel anytime before renewal'],
    ),
  },
  legalLinks: IapLegalLinks(
    termsOfServiceUrl: Uri.parse('https://example.com/terms'),
    privacyPolicyUrl: Uri.parse('https://example.com/privacy'),
    eulaUrl: Uri.parse('https://example.com/eula'),
  ),
);

// 1. Expose once near the root of your app:
IapKitScope(
  iap: iap,
  defaultPaywallConfig: paywallConfig,
  child: MyApp(),
);

// 2. Gate any paid action from a single centralized trigger:
await IapPaywall.requireEntitlement(
  context,
  entitlementId: 'pro',
  onGranted: () => openProFeature(),
);

// 3. Or open the paywall directly for upsells / coin packs:
final result = await IapPaywall.show(context);

// 4. Or declaratively swap UI when entitlements change:
IapEntitlementGate(
  entitlementId: 'pro',
  lockedTitle: 'Pro Workspace',
  child: const ProWorkspace(),
);
```

### Key UI Building Blocks

- **`IapPaywallConfig`, `IapBenefit`, `IapPlanDisplayConfig`, `IapLegalLinks`, `IapPaywallPresentation`, `IapPaywallTheme`**: Configure titles, benefits, plan highlights/badges, adaptive vs. modal sheet/dialog/fullscreen presentation, light/dark themes, and legal links.
- **`IapPaywallView`**: Embeddable pure-Widgets storefront panel (works seamlessly inside `material_ui`, legacy Material, Cupertino, or custom `WidgetsApp` trees) with responsive scrolling, docked primary CTA, Paystack receipt email input when needed, Restore Purchases, and Manage Subscription.
- **`IapBillingPeriodFormatter` & `IapBillingTermsBuilder`**: Parses ISO 8601 durations (`P1W`, `P1M`, `P1Y`, StoreKit `SKProductSubscriptionPeriodWrapper` / `SK2Product`, Google Play `PricingPhase`, Paystack intervals), calculates savings percentages, summarizes free-trial and discounted introductory offers, and builds store-specific auto-renewal disclosures.

### Android Plan Upgrades/Downgrades

```dart
await iap.buy(
  yearlyProduct,
  offerId: yearlyOffer.id,
  subscriptionChange: const IapSubscriptionChange(
    oldProductId: 'pro_monthly',
    replacementMode: IapReplacementMode.withTimeProration,
  ),
);
```

### Paystack Subscription Cancellation & Web Callbacks

```dart
// On Web returning from Paystack same-tab checkout (?reference=xxx):
await iap.handleLaunchUri(Uri.base);

// Cancel auto-renewal on a Paystack subscription (access lasts until expiry):
await iap.cancelPaystackSubscription('pro_monthly');
```
