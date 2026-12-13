# Google Play Billing Setup

`GooglePlayModule` verifies purchases via the Google Play Developer API (`purchases.subscriptionsv2` and `purchases.productsv2` with fallback to `purchases.products`), performs server-side acknowledge/consume actions, and authenticates Real-Time Developer Notifications (RTDN) over Cloud Pub/Sub push.

## 1. Service Account & Play Console Permissions

1. In Google Cloud Console, enable the **Google Play Android Developer API** (`androidpublisher.googleapis.com`).
2. Create a Service Account (or use your Cloud Run / Cloud Functions runtime service account via `GooglePlayAuth.applicationDefault()`).
3. In **Google Play Console → Users and permissions**, invite the service account email and grant **View financial data, orders, and cancellation survey responses** and **Manage orders and subscriptions** for your app.
   > Note: Newly granted Play Console permissions can take up to 24 hours to propagate, or be triggered immediately by editing a dummy product description.

```dart
final googlePlay = GooglePlayModule(
  packageName: 'com.example.myapp',
  auth: GooglePlayAuth.serviceAccountJson(
    File(Platform.environment['GOOGLE_PLAY_SA_JSON']!).readAsStringSync(),
  ),
  pushAuth: PubSubPushAuth.oidc(
    audience: 'https://api.example.com/iap/webhooks/google-play',
    serviceAccountEmail: 'pubsub-push@my-project.iam.gserviceaccount.com',
  ),
);
```

## 2. Real-Time Developer Notifications (RTDN) & Pub/Sub Push

1. Create a Cloud Pub/Sub topic (e.g. `play-rtdn`).
2. Grant `google-play-developer-notifications@system.gserviceaccount.com` the **Pub/Sub Publisher** (`roles/pubsub.publisher`) role on that topic.
3. In **Google Play Console → Monetize → Monetization setup**, paste the topic name under **Real-time developer notifications** and click **Send test notification**.
4. Create a **Push** subscription on the topic:
   - **Endpoint URL**: `https://<your-api-host><mount-prefix>/webhooks/google-play`
   - Check **Enable authentication** and choose a dedicated push service account (grant it `roles/iam.serviceAccountTokenCreator` as needed by Pub/Sub).
   - Set **Audience** to the exact endpoint URL configured in `PubSubPushAuth.oidc(audience: ...)`.

## 3. Lifecycle & Store Conformance Notes

- **Acknowledge & Consume**: `GooglePlayModule` executes `:acknowledge` (subscriptions and non-consumables) or `:consume` (consumables) after the server persists the grant, avoiding Google's 3-day automatic refund window. The Flutter client must always pass `autoConsume: false` and call `completePurchase` only when `finishTransaction == true`.
- **Upgrades / Downgrades**: When `linkedPurchaseToken` is returned by `subscriptionsv2`, `IapService` automatically supersedes the old subscription record so users do not hold duplicate active subscriptions.
- **Grace Period vs. Account Hold**: `SUBSCRIPTION_STATE_IN_GRACE_PERIOD` grants access until `lineItems[0].expiryTime`; `SUBSCRIPTION_STATE_ON_HOLD` and `SUBSCRIPTION_STATE_PAUSED` deny access (`grantsAccess == false`).
- **Trial Detection**: `SubscriptionPurchaseV2` omits offer pricing phase details without a separate catalog lookup; `isTrial` inspects `offerDetails.offerTags` / `offerDetails.offerId` for `"trial"` as a heuristic.
- **License Testing**: Add tester Gmail accounts under **Play Console → Setup → License testing**; test purchases carry `testPurchase` / `testPurchaseContext` and surface `Entitlement.isSandbox == true`.
