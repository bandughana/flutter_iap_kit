# iap_kit_serverpod

Serverpod 4 backend adapter for `iap_kit_server`.

Provides:
- `ServerpodIapRepository`: PostgreSQL-backed `IapRepository` using Serverpod's `Database` (`unsafeQuery` / `unsafeExecute` / `transaction`) and sharing `IapPostgresSchema`.
- `IapEndpointMixin`: RPC `Endpoint` mixin (`verify`, `entitlements`, `paystackProducts`, `paystackCheckout`, `paystackManage`).
- `mountIapKitWebhooks` & `mountIapKitRoutes`: `WebServer` routes preserving verbatim raw request body bytes for webhook signature verification, plus `serverpodSessionAuthenticator`.

## Database Migration

Run idempotently on startup or paste `IapPostgresSchema().ddl` into a Serverpod SQL migration file:

```dart
final repository = ServerpodIapRepository(() => pod.createSession());
await repository.migrate();

// Or inspect raw SQL DDL for migrations:
print(IapPostgresSchema().ddl);
```

## Server Setup

```dart
import 'package:iap_kit_serverpod/iap_kit_serverpod.dart';
import 'package:serverpod/serverpod.dart';

late final IapService iapService;

class BillingEndpoint extends Endpoint with IapEndpointMixin {
  @override
  IapService get iapService => globalIapService;
}

Future<void> configureIap(Serverpod pod, ProductCatalog catalog) async {
  final repo = ServerpodIapRepository(() => pod.createSession());
  await repo.migrate();

  final service = IapService(
    catalog: catalog,
    repository: repo,
    appStore: appStoreModule,
    googlePlay: googlePlayModule,
    paystack: paystackModule,
  );
  globalIapService = service;

  final handler = IapHttpHandler(
    service,
    authenticate: serverpodSessionAuthenticator(),
  );

  // Mount only webhooks when clients use BillingEndpoint RPC:
  mountIapKitWebhooks(pod.webServer, handler, prefix: '/iap');

  // Or mount all REST endpoints + webhooks on pod.webServer:
  // mountIapKitRoutes(pod.webServer, handler, prefix: '/iap');
}
```

## Flutter Client Integration (Serverpod RPC)

If clients talk to `BillingEndpoint` over Serverpod RPC instead of REST HTTP, implement `IapBackend` in your Flutter app:

```dart
import 'dart:convert';
import 'package:iap_kit_flutter/iap_kit_flutter.dart';

class ServerpodIapBackend implements IapBackend {
  ServerpodIapBackend(this.client);
  final Client client;

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(VerifyPurchaseRequest request) async {
    final json = await client.billing.verify(jsonEncode(request.toJson()));
    return VerifyPurchaseResponse.fromJson(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<EntitlementSnapshot> fetchEntitlements() async {
    final json = await client.billing.entitlements();
    return EntitlementSnapshot.fromJson(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() async {
    final json = await client.billing.paystackProducts();
    return PaystackProductsResponse.fromJson(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) async {
    final json = await client.billing.paystackCheckout(jsonEncode(request.toJson()));
    return PaystackCheckoutResponse.fromJson(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) async {
    final json = await client.billing.paystackManage(jsonEncode(request.toJson()));
    return PaystackManageResponse.fromJson(jsonDecode(json) as Map<String, Object?>);
  }
}
```
