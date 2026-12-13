# flutter_iap_kit

Production-grade, store-compliant In-App Purchases, Subscriptions, and pluggable Web/Desktop checkout toolkit for **Flutter** and **Dart** backends.

## Architecture Overview

Every entitlement decision is **server-authoritative**: the Flutter client passes raw proof tokens (`App Store StoreKit 2 signed JWS`, `Google Play purchaseToken`, or `Paystack transaction reference`) to your backend, and your backend verifies with Apple/Google/Paystack, records purchases and coin ledger entries transactionally, and returns canonical `EntitlementSnapshot`s.

```
┌─────────────────────────────────────────────────────────────────────────┐
│ Flutter Client (iap_kit_flutter)                                        │
│  ├─ Mobile/macOS ──► StoreKit 2 / Play Billing + AccountToken (UUIDv5)  │
│  ├─ Web/Desktop  ──► Pluggable PaymentProvider (PaystackPaymentProvider)│
│  └─ Paywall UI   ──► IapKitScope · IapPaywall.requireEntitlement/show ·  │
│                      IapEntitlementGate · Store Disclosure & Plan Views │
└───────────────────────────────────┬─────────────────────────────────────┘
                                    │ POST /verify, GET /entitlements, ...
                                    ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ Backend Adapters & Core (iap_kit_server)                                │
│  ├─ Adapters: iap_kit_relic │ iap_kit_firebase_functions │ iap_kit_serverpod
│  │            (or any Shelf / Dart Frog router via IapHttpHandler)      │
│  ├─ Verifiers: AppStoreModule (X.509 G3 root/JWS + Server API V2)       │
│  │             GooglePlayModule (Service Account + productsv2/subs v2)  │
│  │             PaystackModule (Initialize, Verify, Manage/Cancel, HMAC) │
│  └─ Storage:   InMemoryIapRepository │ PostgresIapRepository            │
│                FirestoreIapRepository │ ServerpodIapRepository          │
└─────────────────────────────────────────────────────────────────────────┘
```

## Workspace Packages

| Package | Purpose | Path |
|---|---|---|
| `iap_kit_core` | Shared `ProductCatalog`, `EntitlementSnapshot`, `AccountToken` (UUIDv5), and REST wire DTOs | [packages/iap_kit_core](packages/iap_kit_core) |
| `iap_kit_flutter` | Store-compliant Flutter controller (`IapKit`), StoreKit 2 / Play Billing wrapper, `PaystackPaymentProvider`, and prebuilt pure-Widgets Paywall & centralized trigger UI (`IapPaywall`, `IapKitScope`, `IapEntitlementGate`) | [packages/iap_kit_flutter](packages/iap_kit_flutter) |
| `iap_kit_server` | Store verifiers (`AppStoreModule`, `GooglePlayModule`, `PaystackModule`), `EntitlementEngine`, `IapService`, `IapHttpHandler` | [packages/iap_kit_server](packages/iap_kit_server) |
| `iap_kit_postgres` | Atomic PostgreSQL repository (`PostgresIapRepository`, `IapPostgresSchema`) via `package:postgres` v3 | [packages/iap_kit_postgres](packages/iap_kit_postgres) |
| `iap_kit_firestore` | Atomic Firestore repository (`FirestoreIapRepository`, REST/Cloud Firestore transaction support) | [packages/iap_kit_firestore](packages/iap_kit_firestore) |
| `iap_kit_relic` | Relic 2 HTTP adapter preserving raw body bytes (`mountIapKit`, `bearerTokenAuthenticator`) | [packages/iap_kit_relic](packages/iap_kit_relic) |
| `iap_kit_firebase_functions` | Dart Firebase Functions HTTP/webhook adapter & Firebase Auth JWT verification (`iapShelfHandler`, `IapFirebaseCallables`) | [packages/iap_kit_firebase_functions](packages/iap_kit_firebase_functions) |
| `iap_kit_serverpod` | Serverpod 4 adapter (`ServerpodIapRepository`, `IapEndpointMixin`, `mountIapKitRoutes`, `mountIapKitWebhooks`) | [packages/iap_kit_serverpod](packages/iap_kit_serverpod) |

## Store Compliance Guarantees

- **Apple App Store (StoreKit 2)**:
  - Offline cryptographic X.509 leaf->intermediate->Apple Root CA G3 ES256 JWS verification + bundle/environment/accountToken checks + App Store Server API V2 lookup & App Store Server Notifications V2 deduplication.
  - `AccountToken.forUser(userId)` (deterministic RFC 4122 UUIDv5) passed in `applicationUserName` / `appAccountToken`.
  - Transactions finished (`completePurchase`) strictly when `VerifyPurchaseResponse.finishTransaction == true` (never finishing on pending/Ask-to-Buy or transient server outages).
- **Google Play Billing**:
  - Service-account OAuth2 JWT assertions supporting `subscriptionsv2.get`, `subscriptionsv2.acknowledge`, `productsv2` (with v1 fallback), `products.consume`, `voidedpurchases.list`, and RS256 OIDC JWT verification for Cloud Pub/Sub RTDN webhooks.
  - `autoConsume: false` on Android consumables so the server credits the ledger idempotently before consuming.
  - Subscription upgrades/downgrades via `IapSubscriptionChange` (`ChangeSubscriptionParam` + `ReplacementMode`) and base-plan filtering (`googlePlayBasePlanIds`).
  - Double-billing prevention across linked purchase tokens (`linkedPurchaseToken` supersession) and across stores/Paystack (`409 already_owned`).
- **Paystack (Web & Desktop)**:
  - Server-authoritative prices and checkout initialization (client never specifies price or currency).
  - Constant-time HMAC-SHA512 webhook signature validation on verbatim raw HTTP request bytes, callback URL allow-listing, hosted card management links, and cancel-at-period-end (`POST /subscription/disable`).
  - Flutter Web `sameTab` redirect recovery via `handleLaunchUri` and Desktop `externalBrowser` polling with immediate wake-up on `AppLifecycleState.resumed`.
- **Storefront Disclosure & Centralized Gating UI (`iap_kit_flutter`)**:
  - Built purely on `package:flutter/widgets.dart` (`IapPaywall.show`, `IapPaywall.requireEntitlement`, `IapPaywallView`, `IapKitScope`, `IapEntitlementGate`) so any host (`material_ui`, legacy Material, Cupertino, custom `WidgetsApp`) complies with Google Play & Apple App Store guidelines out of the box.
  - Automatically extracts localized store pricing, ISO 8601 billing cycles, introductory/free-trial conversion terms, savings percentages (`IapBillingPeriodFormatter`), benefits, plan highlights, Restore Purchases, Manage Subscription, legal links (`IapLegalLinks`), and store-specific auto-renewal / cancellation copy (`IapBillingTermsBuilder`).

## Quickstart

### 1. Define Shared Product Catalog (`iap_kit_core`)

```dart
final catalog = ProductCatalog([
  const ProductDefinition(
    id: 'pro_monthly',
    type: ProductType.subscription,
    entitlements: {'pro'},
    appStoreProductId: 'com.example.pro.monthly',
    googlePlayProductId: 'pro_monthly',
    googlePlayBasePlanIds: {'monthly'},
    paystack: PaystackProductConfig.subscription(planCode: 'PLN_pro_monthly'),
  ),
  const ProductDefinition(
    id: 'coins_100',
    type: ProductType.consumable,
    credits: CreditGrant(currency: 'coins', amount: 100),
    appStoreProductId: 'com.example.coins.100',
    googlePlayProductId: 'coins_100',
    paystack: PaystackProductConfig.oneTime(amount: 499, currency: 'USD'),
  ),
]);
```

### 2. Wire Your Chosen Server Adapter

- **Relic 2**: `RelicApp()..mountIapKit(iapHandler, prefix: '/iap');` — see [packages/iap_kit_relic/example/server.dart](packages/iap_kit_relic/example/server.dart).
- **Firebase Functions (Dart)**: `iapShelfHandler(iapHandler)` — see [packages/iap_kit_firebase_functions/example/bin/server.dart](packages/iap_kit_firebase_functions/example/bin/server.dart).
- **Serverpod 4**: mix `IapEndpointMixin` into an `Endpoint` and call `mountIapKitWebhooks(pod.webServer, iapHandler)` — see [packages/iap_kit_serverpod/README.md](packages/iap_kit_serverpod/README.md).
- **Shelf / Dart Frog**: bridge any HTTP framework using `IapHttpHandler.handle(IapHttpRequest(...))`.

### 3. Initialize Flutter Client & Centralized Paywall (`iap_kit_flutter`)

```dart
final iap = IapKit(
  catalog: catalog,
  backend: HttpIapBackend(
    baseUri: Uri.parse('https://api.example.com/iap'),
    authTokenProvider: () => auth.getIdToken(),
  ),
  userIdProvider: () => auth.currentUserId,
  userEmailProvider: () => auth.currentUserEmail,
  defaultPaywallConfig: paywallConfig,
  paymentProviders: [
    PaystackPaymentProvider(
      backend: backend,
      defaultEmailProvider: () => auth.currentUserEmail,
      callbackUrl: 'https://app.example.com/billing',
    ),
  ],
);

await iap.initialize();

// Provide via IapKitScope near app root, then gate any paid feature in one call:
await IapPaywall.requireEntitlement(
  context,
  entitlementId: 'pro',
  onGranted: () => openProWorkspace(),
);
```

See the runnable standalone app in [packages/iap_kit_flutter/example](packages/iap_kit_flutter/example).

## Development & Testing

```bash
# Resolve workspace packages
flutter pub get

# Static analysis across all Dart workspace packages
dart analyze packages

# Pure Dart package tests
dart test packages/iap_kit_core packages/iap_kit_server packages/iap_kit_postgres \
  packages/iap_kit_firestore packages/iap_kit_relic packages/iap_kit_firebase_functions \
  packages/iap_kit_serverpod

# Optional: run PostgreSQL integration suite against Docker
docker run --rm -d --name iap_pg -e POSTGRES_PASSWORD=postgres -p 55432:5432 postgres:17-alpine
IAP_KIT_PG_URL='postgres://postgres:postgres@127.0.0.1:55432/postgres?sslmode=disable' \
  dart test packages/iap_kit_postgres
docker stop iap_pg

# Flutter client tests & standalone example web build
cd packages/iap_kit_flutter && flutter analyze && flutter test
cd example && flutter pub get && flutter analyze && flutter test && flutter build web
```
