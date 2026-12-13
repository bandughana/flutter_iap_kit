import 'package:firebase_functions/firebase_functions.dart';
import 'package:iap_kit_firebase_functions/iap_kit_firebase_functions.dart';
import 'package:iap_kit_server/iap_kit_server.dart';

final paystackSecret = defineSecret('PAYSTACK_SECRET_KEY');
final appleP8Key = defineSecret('APPLE_P8_PRIVATE_KEY');

Future<void> main(List<String> args) async {
  await runFunctions((firebase) {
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

    // In production, use FirestoreIapRepository(firebase.adminApp.firestore())
    // from package:iap_kit_firestore instead of InMemoryIapRepository.
    final repository = InMemoryIapRepository();

    late final service = IapService(
      catalog: catalog,
      repository: repository,
      paystack: PaystackModule(secretKey: paystackSecret.value()),
    );
    late final httpHandler = IapHttpHandler(
      service,
      authenticate: firebaseAuthAuthenticator(firebase.adminApp),
    );
    late final callables = IapFirebaseCallables(service);

    // 1. Unified HTTPS function (handles REST + App Store / Play / Paystack webhooks).
    firebase.https.onRequest(
      name: 'iap',
      // ignore: non_const_argument_for_const_parameter
      options: HttpsOptions(secrets: [paystackSecret, appleP8Key]),
      iapShelfHandler(httpHandler),
    );

    // 2. Optional typed Firebase Callables for client RPCs.
    firebase.https.onCall(
      name: 'iapVerify',
      // ignore: non_const_argument_for_const_parameter
      options: CallableOptions(secrets: [paystackSecret, appleP8Key]),
      callables.verify,
    );
    firebase.https.onCall(
      name: 'iapEntitlements',
      callables.entitlements,
    );
    firebase.https.onCall(
      name: 'iapPaystackProducts',
      // ignore: non_const_argument_for_const_parameter
      options: CallableOptions(secrets: [paystackSecret]),
      callables.paystackProducts,
    );
    firebase.https.onCall(
      name: 'iapPaystackCheckout',
      // ignore: non_const_argument_for_const_parameter
      options: CallableOptions(secrets: [paystackSecret]),
      callables.paystackCheckout,
    );
    firebase.https.onCall(
      name: 'iapPaystackManage',
      // ignore: non_const_argument_for_const_parameter
      options: CallableOptions(secrets: [paystackSecret]),
      callables.paystackManage,
    );
  });
}
