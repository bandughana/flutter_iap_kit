# Apple App Store Setup

`AppStoreModule` implements StoreKit 2 signed transaction verification (`JWSTransaction`), App Store Server API v1 queries, and App Store Server Notifications V2 webhooks.

## 1. App Store Connect API Key

1. Open **App Store Connect → Users and Access → Integrations → In-App Purchase**.
2. Click **Generate In-App Purchase Key** (or **+**), name it (e.g. `iap_kit_server`), and download the `.p8` file (`SubscriptionKey_<KEY_ID>.p8`).
3. Note the **Issuer ID** (UUID at top of page) and **Key ID**.

```dart
final appStore = AppStoreModule(
  bundleId: 'com.example.myapp',
  appAppleId: 1234567890, // Optional in sandbox, recommended for production
  apiKey: AppStoreServerApiKey(
    issuerId: Platform.environment['APPLE_ISSUER_ID']!,
    keyId: Platform.environment['APPLE_KEY_ID']!,
    privateKeyPem: File(Platform.environment['APPLE_P8_PATH']!).readAsStringSync(),
  ),
  environments: AppStoreEnvironmentPolicy.productionWithSandboxFallback,
);
```

## 2. App Store Server Notifications V2

1. Open **App Store Connect → Apps → Your App → App Information → App Store Server Notifications**.
2. Set both the **Production Server URL** and **Sandbox Server URL** to:
   `https://<your-api-host><mount-prefix>/webhooks/app-store` (for default mount `/iap`, this is `/iap/webhooks/app-store`).
3. Select **Version 2 Notifications**.
4. You can test delivery via the App Store Server API **Request a Test Notification** endpoint (`TEST` events are verified and acknowledged with HTTP `200`).

## 3. Product Types & Verification Behavior

- **Auto-Renewable Subscriptions**: Verified locally (JWS x5c chain against embedded Apple Root CA - G3) and cross-checked with `/inApps/v1/transactions/{txId}` + `/inApps/v1/subscriptions/{originalTxId}`. Grace period (`status == 4`) grants access until `gracePeriodExpiresDate`; billing retry (`status == 3`) maps to `PurchaseState.onHold` (no access).
- **Non-Consumables**: Keyed by `originalTransactionId`.
- **Consumables**: Keyed by `transactionId` so each purchase credits the ledger once.
- **Non-Renewing Subscriptions**: Treated as unsupported unless explicitly declared as `ProductType.nonConsumable` in your `ProductCatalog`.
- **Note**: Online OCSP revocation checking for leaf/intermediate certificates is not performed; Apple Root CA - G3 pinning, intermediate CA + WWDR OID (`1.2.840.113635.100.6.2.1`), leaf signing OID (`1.2.840.113635.100.6.11.1`), certificate validity at `signedDate`, and ES256 signature verification are enforced strictly offline.
