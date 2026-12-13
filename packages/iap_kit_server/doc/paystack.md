# Paystack Setup

`PaystackModule` powers one-time purchases and recurring plan subscriptions on platforms where native store billing is not required (Web, Windows, Linux, and optionally macOS).

## 1. Dashboard Configuration

1. Open **Paystack Dashboard → Settings → API Keys & Webhooks**.
2. Copy your **Secret Key** (`sk_test_...` for Test Mode, `sk_live_...` for Live Mode). **Never** embed the secret key in the Flutter client.
3. Set the **Webhook URL** to:
   `https://<your-api-host><mount-prefix>/webhooks/paystack`
   (for default mount `/iap`, `/iap/webhooks/paystack`).
4. Under **Products / Plans**, create a subscription plan for each `ProductType.subscription` in your `ProductCatalog` and put its `PLN_...` code in `PaystackProductConfig.subscription(planCode: 'PLN_...')`.
5. Configure `IapService.paystackCallbackUrls` with your allowed client return URL prefixes (for open-redirect protection), e.g. `['https://app.example.com/', 'http://localhost']`.

```dart
final paystack = PaystackModule(
  secretKey: Platform.environment['PAYSTACK_SECRET_KEY']!,
  defaultCallbackUrl: 'https://app.example.com/billing/return',
  failedPaymentGracePeriod: const Duration(days: 3),
);
```

## 2. Currencies & Amounts

- All one-time amounts in `PaystackProductConfig.oneTime` are in the currency's **lowest denomination** (kobo for `NGN`, pesewas for `GHS`, cents for `USD`/`ZAR`/`KES`).
- Subscription amounts, currencies, and intervals are fetched directly from Paystack's `/plan/:code` endpoint so Paystack remains the single source of truth for pricing.

## 3. Webhook Security & Lifecycle

- Every inbound webhook must pass constant-time `x-paystack-signature` HMAC-SHA512 verification over the **raw** request body bytes.
- Optionally enable `verifySourceIp: true` to require Paystack's documented egress IPs (`52.31.139.75`, `52.49.173.169`, `52.214.14.220`) — only enable this if your reverse proxy strips/overwrites client-supplied `X-Forwarded-For` headers.
- Subscription status mapping:
  - `active` → `PurchaseState.active` (`willRenew: true`)
  - `non-renewing` → `PurchaseState.active` (`willRenew: false`, active until `next_payment_date`)
  - `attention` → `PurchaseState.inGracePeriod` until `next_payment_date + failedPaymentGracePeriod`, then `PurchaseState.onHold`
  - `cancelled` → `PurchaseState.active` (`willRenew: false`) while `next_payment_date` is still in the future, then `PurchaseState.expired`
  - `completed` → `PurchaseState.expired`
- `refund.processed` revokes the corresponding purchase record (and claws back consumable credits if configured).
