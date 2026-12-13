# iap_kit_server

Framework-agnostic Dart backend for verifying purchases, managing entitlements & consumable credit ledgers, and handling store webhooks across:

- **Apple App Store** (`AppStoreModule`): StoreKit 2 JWS `x5c` offline chain verification against pinned Apple Root CA - G3, App Store Server API v1 (ES256 JWT + automatic production→sandbox `4040010` fallback), and App Store Server Notifications V2. See [doc/app_store.md](doc/app_store.md).
- **Google Play Billing** (`GooglePlayModule`): `purchases.subscriptionsv2` & `purchases.productsv2` (with `purchases.products` fallback), automatic server-side `:acknowledge` / `:consume`, and Cloud Pub/Sub RTDN verification (OIDC RS256 JWKS or query secret). See [doc/google_play.md](doc/google_play.md).
- **Paystack** (`PaystackModule`): Hosted checkout initialization, transaction/subscription verification, subscription cancel/manage links, plan price caching, and raw-body HMAC-SHA512 webhook verification. See [doc/paystack.md](doc/paystack.md).

## Usage

```dart
final service = IapService(
  catalog: myCatalog,
  repository: myRepository, // InMemory, Postgres, Firestore, or Serverpod
  appStore: AppStoreModule(...),
  googlePlay: GooglePlayModule(...),
  paystack: PaystackModule(...),
);

final handler = IapHttpHandler(
  service,
  authenticate: (request) async => verifyYourJwt(request.header('authorization')),
);
```

Mount `handler` using any adapter package:
- `iap_kit_relic`
- `iap_kit_firebase_functions`
- `iap_kit_serverpod`
