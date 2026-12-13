# iap_kit_firebase_functions

Cloud Functions for Firebase (Dart) and Shelf adapter for `iap_kit_server`.

## Deployment Setup

1. Enable experimental Dart support in the Firebase CLI:
   ```bash
   firebase experiments:enable dartfunctions
   ```
2. Configure `firebase.json`:
   ```json
   {
     "functions": [
       {
         "source": ".",
         "codebase": "default",
         "runtime": "dart3"
       }
     ]
   }
   ```
3. Store credentials in Secret Manager (`defineSecret`):
   ```bash
   firebase functions:secrets:set PAYSTACK_SECRET_KEY
   firebase functions:secrets:set APPLE_P8_PRIVATE_KEY
   ```
4. Deploy:
   ```bash
   firebase deploy --only functions
   ```

## HTTP vs. Callables

- **`onRequest` (`iapShelfHandler`)**: Handles all client endpoints *and* store webhooks (`/webhooks/app-store`, `/webhooks/google-play`, `/webhooks/paystack`) using raw request bytes. Authenticate client endpoints with `firebaseAuthAuthenticator(firebase.adminApp)`.
- **`onCall` (`IapFirebaseCallables`)**: Optional Firebase Callable endpoints (`iapVerify`, `iapEntitlements`, `iapPaystackProducts`, `iapPaystackCheckout`, `iapPaystackManage`) that automatically use Firebase Auth context (`request.auth.uid`).

### Flutter `IapBackend` for Callables

```dart
class FirebaseCallablesIapBackend implements IapBackend {
  FirebaseCallablesIapBackend(this.functions);
  final FirebaseFunctions functions;

  Future<Map<String, Object?>> _call(String name, [Object? data]) async {
    final res = await functions.httpsCallable(name).call<Map<Object?, Object?>>(data);
    return res.data.cast<String, Object?>();
  }

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(
    VerifyPurchaseRequest request,
  ) async => VerifyPurchaseResponse.fromJson(
    await _call('iapVerify', request.toJson()),
  );

  @override
  Future<EntitlementSnapshot> fetchEntitlements() async =>
      EntitlementSnapshot.fromJson(await _call('iapEntitlements'));

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() async =>
      PaystackProductsResponse.fromJson(await _call('iapPaystackProducts'));

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) async => PaystackCheckoutResponse.fromJson(
    await _call('iapPaystackCheckout', request.toJson()),
  );

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) async => PaystackManageResponse.fromJson(
    await _call('iapPaystackManage', request.toJson()),
  );
}
```
