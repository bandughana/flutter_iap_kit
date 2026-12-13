import 'dart:io';

import 'package:iap_kit_relic/iap_kit_relic.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:relic/relic.dart';

/// Example Relic 2 server wiring `iap_kit_server` with environment-configured
/// Apple App Store, Google Play, and Paystack modules.
Future<void> main() async {
  final catalog = ProductCatalog([
    const ProductDefinition(
      id: 'pro_monthly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'dev.iapkit.pro.monthly',
      googlePlayProductId: 'pro_sub',
      googlePlayBasePlanIds: {'monthly'},
      paystack: PaystackProductConfig.subscription(planCode: 'PLN_monthly'),
    ),
    const ProductDefinition(
      id: 'coins_100',
      type: ProductType.consumable,
      credits: CreditGrant(currency: 'coins', amount: 100),
      appStoreProductId: 'dev.iapkit.coins.100',
      googlePlayProductId: 'coins_100',
      paystack: PaystackProductConfig.oneTime(amount: 50000, currency: 'NGN'),
    ),
  ]);

  final env = Platform.environment;

  AppStoreModule? appStore;
  if (env['APPLE_ISSUER_ID'] != null &&
      env['APPLE_KEY_ID'] != null &&
      env['APPLE_P8_PATH'] != null) {
    appStore = AppStoreModule(
      bundleId: env['APPLE_BUNDLE_ID'] ?? 'dev.iapkit.example',
      apiKey: AppStoreServerApiKey(
        issuerId: env['APPLE_ISSUER_ID']!,
        keyId: env['APPLE_KEY_ID']!,
        privateKeyPem: File(env['APPLE_P8_PATH']!).readAsStringSync(),
      ),
    );
  }

  GooglePlayModule? googlePlay;
  if (env['GOOGLE_PLAY_SA_JSON'] != null) {
    googlePlay = GooglePlayModule(
      packageName: env['GOOGLE_PLAY_PACKAGE'] ?? 'dev.iapkit.example',
      auth: GooglePlayAuth.serviceAccountJson(
        File(env['GOOGLE_PLAY_SA_JSON']!).readAsStringSync(),
      ),
      pushAuth: env['PUBSUB_AUDIENCE'] != null
          ? PubSubPushAuth.oidc(audience: env['PUBSUB_AUDIENCE']!)
          : PubSubPushAuth.insecureAllowAll(),
    );
  }

  PaystackModule? paystack;
  if (env['PAYSTACK_SECRET_KEY'] != null) {
    paystack = PaystackModule(secretKey: env['PAYSTACK_SECRET_KEY']!);
  }

  final service = IapService(
    catalog: catalog,
    repository: InMemoryIapRepository(),
    appStore: appStore,
    googlePlay: googlePlay,
    paystack: paystack,
  );

  final handler = IapHttpHandler(
    service,
    // Replace with real JWT/session validation in production.
    authenticate: bearerTokenAuthenticator((token) => token),
  );

  final app = RelicApp()..mountIapKit(handler, prefix: '/iap');
  final port = int.tryParse(env['PORT'] ?? '') ?? 8080;
  final server = await app.serve(address: InternetAddress.anyIPv4, port: port);
  print('iap_kit Relic server listening on http://localhost:${server.port}/iap');
}
