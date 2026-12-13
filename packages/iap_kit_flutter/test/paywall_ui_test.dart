import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iap_kit_flutter/iap_kit_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final catalog = ProductCatalog([
    const ProductDefinition(
      id: 'pro_monthly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.monthly',
      googlePlayProductId: 'play_pro_monthly',
      paystack: PaystackProductConfig.subscription(planCode: 'PLN_monthly'),
      title: 'Pro Monthly',
    ),
    const ProductDefinition(
      id: 'pro_yearly',
      type: ProductType.subscription,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.yearly',
      googlePlayProductId: 'play_pro_yearly',
      paystack: PaystackProductConfig.subscription(planCode: 'PLN_yearly'),
      title: 'Pro Yearly',
    ),
    const ProductDefinition(
      id: 'pro_lifetime',
      type: ProductType.nonConsumable,
      entitlements: {'pro'},
      appStoreProductId: 'ios.pro.lifetime',
      googlePlayProductId: 'play_pro_lifetime',
      paystack: PaystackProductConfig.oneTime(amount: 14900, currency: 'USD'),
      title: 'Pro Lifetime',
    ),
    const ProductDefinition(
      id: 'coins_100',
      type: ProductType.consumable,
      credits: CreditGrant(currency: 'coins', amount: 100),
      appStoreProductId: 'ios.coins.100',
      googlePlayProductId: 'play_coins_100',
      paystack: PaystackProductConfig.oneTime(amount: 499, currency: 'USD'),
      title: '100 Coins',
    ),
  ]);

  group('IapBillingPeriodFormatter & IapBillingTermsBuilder', () {
    test('formats ISO 8601 durations cleanly', () {
      expect(IapBillingPeriodFormatter.periodNoun('P7D'), '7 days');
      expect(IapBillingPeriodFormatter.periodNoun('P1W'), 'week');
      expect(IapBillingPeriodFormatter.billingCycleSummary('P1W'), 'Billed weekly');
      expect(IapBillingPeriodFormatter.perPeriodSuffix('P1M'), ' / month');
      expect(IapBillingPeriodFormatter.billingCycleSummary('P1M'), 'Billed monthly');
      expect(IapBillingPeriodFormatter.perPeriodSuffix('P3M'), ' / 3 months');
      expect(
        IapBillingPeriodFormatter.billingCycleSummary('P3M'),
        'Billed every 3 months',
      );
      expect(IapBillingPeriodFormatter.periodNoun('P6M'), '6 months');
      expect(IapBillingPeriodFormatter.perPeriodSuffix('P1Y'), ' / year');
      expect(IapBillingPeriodFormatter.billingCycleSummary('P1Y'), 'Billed annually');
    });

    test('formats multi-phase free trial and discounted intro summaries', () {
      expect(
        IapBillingPeriodFormatter.introOfferSummary(
          const [
            IapPricingPhase(
              formattedPrice: 'Free',
              rawPrice: 0,
              currencyCode: 'USD',
              billingPeriod: 'P7D',
              billingCycleCount: 1,
              recurrenceMode: IapRecurrenceMode.finiteRecurring,
            ),
          ],
          recurringPrice: r'$9.99',
          recurringPeriod: 'P1M',
        ),
        r'7-day free trial, then $9.99 / month',
      );

      expect(
        IapBillingPeriodFormatter.introOfferSummary(
          const [
            IapPricingPhase(
              formattedPrice: r'$2.99',
              rawPrice: 2.99,
              currencyCode: 'USD',
              billingPeriod: 'P1M',
              billingCycleCount: 3,
              recurrenceMode: IapRecurrenceMode.finiteRecurring,
            ),
          ],
          recurringPrice: r'$9.99',
          recurringPeriod: 'P1M',
        ),
        r'$2.99 / month for 3 months, then $9.99 / month',
      );
    });

    test('calculates savings percentage when currencies match', () {
      final monthly = IapProduct(
        definition: catalog.byId('pro_monthly')!,
        store: IapStore.googlePlay,
        storeProductId: 'play_pro_monthly',
        title: 'Pro Monthly',
        description: '',
        price: r'$9.99',
        rawPrice: 9.99,
        currencyCode: 'USD',
        billingPeriod: 'P1M',
      );
      final yearly = IapProduct(
        definition: catalog.byId('pro_yearly')!,
        store: IapStore.googlePlay,
        storeProductId: 'play_pro_yearly',
        title: 'Pro Yearly',
        description: '',
        price: r'$79.99',
        rawPrice: 79.99,
        currencyCode: 'USD',
        billingPeriod: 'P1Y',
      );
      final foreignYearly = IapProduct(
        definition: catalog.byId('pro_yearly')!,
        store: IapStore.googlePlay,
        storeProductId: 'play_pro_yearly',
        title: 'Pro Yearly',
        description: '',
        price: 'EUR 79.99',
        rawPrice: 79.99,
        currencyCode: 'EUR',
        billingPeriod: 'P1Y',
      );

      expect(
        IapBillingPeriodFormatter.savingsPercent(plan: yearly, baseline: monthly),
        33,
      );
      expect(
        IapBillingPeriodFormatter.savingsPercent(
          plan: foreignYearly,
          baseline: monthly,
        ),
        isNull,
      );
    });

    test('generates compliant disclosures per store and product type', () {
      final appleSub = IapProduct(
        definition: catalog.byId('pro_monthly')!,
        store: IapStore.appStore,
        storeProductId: 'ios.pro.monthly',
        title: 'Pro Monthly',
        description: '',
        price: r'$9.99',
        rawPrice: 9.99,
        currencyCode: 'USD',
        billingPeriod: 'P1M',
        pricingPhases: const [
          IapPricingPhase(
            formattedPrice: 'Free',
            rawPrice: 0,
            currencyCode: 'USD',
            billingPeriod: 'P7D',
            billingCycleCount: 1,
            recurrenceMode: IapRecurrenceMode.finiteRecurring,
          ),
          IapPricingPhase(
            formattedPrice: r'$9.99',
            rawPrice: 9.99,
            currencyCode: 'USD',
            billingPeriod: 'P1M',
          ),
        ],
      );
      final appleTerms = IapBillingTermsBuilder.disclosureFor(
        product: appleSub,
        appName: 'LinguaPro',
      );
      expect(appleTerms, contains('LinguaPro'));
      expect(appleTerms, contains('7-day free trial'));
      expect(appleTerms, contains('24 hours'));
      expect(appleTerms, contains('Apple ID'));

      final playSub = IapProduct(
        definition: catalog.byId('pro_yearly')!,
        store: IapStore.googlePlay,
        storeProductId: 'play_pro_yearly',
        title: 'Pro Yearly',
        description: '',
        price: r'$79.99',
        rawPrice: 79.99,
        currencyCode: 'USD',
        billingPeriod: 'P1Y',
      );
      final playTerms = IapBillingTermsBuilder.disclosureFor(product: playSub);
      expect(playTerms, contains('Google Play Subscriptions'));
      expect(playTerms, contains(r'$79.99 per year'));

      final lifetime = IapProduct(
        definition: catalog.byId('pro_lifetime')!,
        store: IapStore.googlePlay,
        storeProductId: 'play_pro_lifetime',
        title: 'Pro Lifetime',
        description: '',
        price: r'$149.00',
        rawPrice: 149,
        currencyCode: 'USD',
      );
      expect(
        IapBillingTermsBuilder.disclosureFor(product: lifetime),
        allOf(contains('one-time purchase'), contains('lifetime access')),
      );

      final coins = IapProduct(
        definition: catalog.byId('coins_100')!,
        store: IapStore.appStore,
        storeProductId: 'ios.coins.100',
        title: '100 Coins',
        description: '',
        price: r'$4.99',
        rawPrice: 4.99,
        currencyCode: 'USD',
      );
      expect(
        IapBillingTermsBuilder.disclosureFor(product: coins),
        allOf(contains('100 coins'), contains('non-recurring')),
      );
    });
  });

  group('IapPaywall & centralized triggers', () {
    late _FakeStoreBillingClient billing;
    late _FakeIapBackend backend;
    late IapPaywallConfig defaultConfig;
    late List<Uri> openedUrls;

    setUp(() {
      openedUrls = [];
      billing = _FakeStoreBillingClient(store: IapStore.googlePlay)
        ..products = [
          const StoreProduct(
            storeProductId: 'play_pro_monthly',
            title: 'Pro Monthly',
            description: 'Monthly access',
            price: r'$9.99',
            rawPrice: 9.99,
            currencyCode: 'USD',
            billingPeriod: 'P1M',
            offers: [
              IapSubscriptionOffer(
                id: 'offer-monthly-trial',
                basePlanId: 'monthly',
                price: r'$9.99',
                rawPrice: 9.99,
                currencyCode: 'USD',
                billingPeriod: 'P1M',
                pricingPhases: [
                  IapPricingPhase(
                    formattedPrice: 'Free',
                    rawPrice: 0,
                    currencyCode: 'USD',
                    billingPeriod: 'P7D',
                    billingCycleCount: 1,
                    recurrenceMode: IapRecurrenceMode.finiteRecurring,
                  ),
                  IapPricingPhase(
                    formattedPrice: r'$9.99',
                    rawPrice: 9.99,
                    currencyCode: 'USD',
                    billingPeriod: 'P1M',
                  ),
                ],
              ),
            ],
          ),
          const StoreProduct(
            storeProductId: 'play_pro_yearly',
            title: 'Pro Yearly',
            description: 'Annual access',
            price: r'$79.99',
            rawPrice: 79.99,
            currencyCode: 'USD',
            billingPeriod: 'P1Y',
          ),
        ];
      backend = _FakeIapBackend();
      defaultConfig = IapPaywallConfig(
        title: 'Unlock Premium',
        subtitle: 'Unlimited access across all your devices.',
        companyOrAppName: 'TestApp',
        productIds: const ['pro_monthly', 'pro_yearly'],
        benefits: const [
          IapBenefit(
            title: 'Full Offline Access',
            description: 'Work seamlessly without connectivity.',
          ),
          IapBenefit(
            title: 'Unlimited Sync',
            description: 'Keep projects updated everywhere.',
            highlighted: true,
          ),
        ],
        plans: const {
          'pro_monthly': IapPlanDisplayConfig(
            recommended: true,
            highlights: ['Cancel anytime on Google Play'],
          ),
          'pro_yearly': IapPlanDisplayConfig(
            highlights: ['Includes priority support'],
          ),
        },
        legalLinks: IapLegalLinks(
          termsOfServiceUrl: Uri.parse('https://example.com/terms'),
          privacyPolicyUrl: Uri.parse('https://example.com/privacy'),
        ),
      );
    });

    testWidgets(
      'IapPaywall.show displays benefits, periods, trials, dynamic disclosures, and legal links',
      (tester) async {
        final iap = IapKit(
          catalog: catalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
          defaultPaywallConfig: defaultConfig,
          observeAppLifecycle: false,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        late BuildContext capturedContext;
        await tester.pumpWidget(
          _TestWidgetsHost(
            iap: iap,
            child: Builder(
              builder: (c) {
                capturedContext = c;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        final future = IapPaywall.show(
          capturedContext,
          urlLauncher: (
            url, {
            LaunchMode mode = LaunchMode.platformDefault,
            String? webOnlyWindowName,
          }) async {
            openedUrls.add(url);
            return true;
          },
        );
        await tester.pumpAndSettle();

        expect(find.text('Unlock Premium'), findsOneWidget);
        expect(find.text('Full Offline Access'), findsOneWidget);
        expect(find.text('Unlimited Sync'), findsOneWidget);
        expect(find.text('Pro Monthly'), findsOneWidget);
        expect(find.text('Pro Yearly'), findsOneWidget);
        expect(find.text('Save 33%'), findsOneWidget);
        expect(find.text(r'7-day free trial, then $9.99 / month'), findsOneWidget);
        expect(
          find.text(r'Start 7-day Free Trial · Then $9.99 / month'),
          findsOneWidget,
        );
        expect(find.text('Cancel anytime on Google Play'), findsOneWidget);
        expect(find.textContaining('Google Play Subscriptions'), findsOneWidget);

        // Switching to Yearly updates CTA & disclosure text dynamically.
        await tester.ensureVisible(find.text('Pro Yearly'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pro Yearly'));
        await tester.pumpAndSettle();
        expect(find.text(r'Subscribe for $79.99 / year'), findsOneWidget);
        expect(find.text('Includes priority support'), findsOneWidget);
        expect(find.textContaining(r'$79.99 per year'), findsOneWidget);

        // Legal links launch cleanly.
        await tester.ensureVisible(find.text('Terms of Service'));
        await tester.tap(find.text('Terms of Service'));
        await tester.pumpAndSettle();
        expect(openedUrls, [Uri.parse('https://example.com/terms')]);

        // Dismiss closes modal with dismissed result.
        await tester.ensureVisible(find.text('Not now'));
        await tester.tap(find.text('Not now'));
        await tester.pumpAndSettle();

        final result = await future;
        expect(result.status, IapPaywallStatus.dismissed);
        expect(result.grantedAccess, isFalse);
      },
    );

    testWidgets(
      'IapPaywall.requireEntitlement opens paywall when locked, buys, closes, and invokes onGranted; skips when already active',
      (tester) async {
        backend.onVerify = (req) async {
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('u1', IapStore.googlePlay),
          );
        };

        final iap = IapKit(
          catalog: catalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
          defaultPaywallConfig: defaultConfig,
          observeAppLifecycle: false,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        late BuildContext hostContext;
        await tester.pumpWidget(
          _TestWidgetsHost(
            iap: iap,
            child: Builder(
              builder: (c) {
                hostContext = c;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        var grantedCalls = 0;
        final gateFuture = IapPaywall.requireEntitlement(
          hostContext,
          entitlementId: 'pro',
          onGranted: () => grantedCalls++,
        );
        await tester.pumpAndSettle();

        // Tap CTA to buy Pro Monthly.
        await tester.tap(
          find.text(r'Start 7-day Free Trial · Then $9.99 / month'),
        );
        await tester.pump();
        expect(billing.buyCalls, 1);

        // Store emits purchased transaction -> server verifies -> modal auto-closes!
        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.googlePlay,
            purchaseId: 'GPA.paywall.1',
            storeProductId: 'play_pro_monthly',
            verificationData: 'tok-paywall-1',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await tester.pumpAndSettle();

        expect(await gateFuture, isTrue);
        expect(grantedCalls, 1);
        expect(find.text('Unlock Premium'), findsNothing);

        // Second call when ALREADY entitled runs immediately without opening paywall!
        final secondCall = await IapPaywall.requireEntitlement(
          hostContext,
          entitlementId: 'pro',
          onGranted: () => grantedCalls++,
        );
        await tester.pumpAndSettle();
        expect(secondCall, isTrue);
        expect(grantedCalls, 2);
        expect(find.text('Unlock Premium'), findsNothing);
      },
    );

    testWidgets(
      'IapPaywall.requireEntitlement supports Restore Purchases and dismissal cancellation',
      (tester) async {
        final verifyRequests = <VerifyPurchaseRequest>[];
        backend.onVerify = (req) async {
          verifyRequests.add(req);
          return VerifyPurchaseResponse(
            outcome: VerificationOutcome.verified,
            finishTransaction: true,
            productId: 'pro_monthly',
            entitlements: _proSnapshot('u1', IapStore.googlePlay),
          );
        };
        billing.onRestore = () {
          billing.emit([
            const StorePurchaseUpdate(
              store: IapStore.googlePlay,
              purchaseId: 'GPA.restore.1',
              storeProductId: 'play_pro_monthly',
              verificationData: 'tok-restore-1',
              status: StorePurchaseStatus.restored,
              pendingCompletePurchase: true,
            ),
          ]);
        };

        final iap = IapKit(
          catalog: catalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
          defaultPaywallConfig: defaultConfig,
          observeAppLifecycle: false,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        late BuildContext hostContext;
        await tester.pumpWidget(
          _TestWidgetsHost(
            iap: iap,
            child: Builder(
              builder: (c) {
                hostContext = c;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        var grantedCount = 0;
        // First dismiss -> returns false, no grant.
        final dismissedFuture = IapPaywall.requireEntitlement(
          hostContext,
          entitlementId: 'pro',
          onGranted: () => grantedCount++,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Not now'));
        await tester.tap(find.text('Not now'));
        await tester.pumpAndSettle();
        expect(await dismissedFuture, isFalse);
        expect(grantedCount, 0);

        // Open again and tap Restore Purchases -> unlocks & calls onGranted.
        final restoreFuture = IapPaywall.requireEntitlement(
          hostContext,
          entitlementId: 'pro',
          onGranted: () => grantedCount++,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Restore Purchases'));
        await tester.tap(find.text('Restore Purchases'));
        await tester.pumpAndSettle();
        expect(await restoreFuture, isTrue);
        expect(verifyRequests.single.isRestore, isTrue);
        expect(grantedCount, 1);
      },
    );

    testWidgets(
      'IapEntitlementGate reacts automatically to IapKit.entitlements',
      (tester) async {
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          productId: 'pro_monthly',
          entitlements: _proSnapshot('u1', IapStore.googlePlay),
        );

        final iap = IapKit(
          catalog: catalog,
          backend: backend,
          userIdProvider: () => 'u1',
          storeBillingClient: billing,
          defaultPaywallConfig: defaultConfig,
          observeAppLifecycle: false,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        await tester.pumpWidget(
          _TestWidgetsHost(
            iap: iap,
            child: const IapEntitlementGate(
              entitlementId: 'pro',
              lockedTitle: 'Pro Workspace Locked',
              unlockButtonLabel: 'Go Pro',
              child: Text('Pro Dashboard Active'),
            ),
          ),
        );

        expect(find.text('Pro Workspace Locked'), findsOneWidget);
        expect(find.text('Pro Dashboard Active'), findsNothing);

        billing.emit([
          const StorePurchaseUpdate(
            store: IapStore.googlePlay,
            purchaseId: 'GPA.gate.1',
            storeProductId: 'play_pro_monthly',
            verificationData: 'tok-gate-1',
            status: StorePurchaseStatus.purchased,
            pendingCompletePurchase: true,
          ),
        ]);
        await tester.pumpAndSettle();

        expect(find.text('Pro Workspace Locked'), findsNothing);
        expect(find.text('Pro Dashboard Active'), findsOneWidget);
      },
    );

    testWidgets(
      'Paystack paywall collects customer email via EditableText when absent and completes purchase',
      (tester) async {
        final noNativeBilling = _FakeStoreBillingClient(store: null);
        backend.onPaystackProducts = () async => const PaystackProductsResponse([
          PaystackProductInfo(
            productId: 'pro_monthly',
            amount: 500000,
            currency: 'NGN',
            interval: 'monthly',
            name: 'Pro Monthly',
          ),
        ]);
        backend.onCreateCheckout = (req) async {
          expect(req.email, 'buyer@example.com');
          return const PaystackCheckoutResponse(
            authorizationUrl: 'https://checkout.paystack.com/pw-1',
            accessCode: 'acc-pw-1',
            reference: 'ref-pw-1',
          );
        };
        backend.onVerify = (req) async => VerifyPurchaseResponse(
          outcome: VerificationOutcome.verified,
          finishTransaction: true,
          productId: 'pro_monthly',
          entitlements: _proSnapshot('u-web', IapStore.paystack),
        );

        final paystack = PaystackPaymentProvider(
          backend: backend,
          checkoutMode: PaystackCheckoutMode.externalBrowser,
          pollIntervals: const [Duration(milliseconds: 5)],
          urlLauncher: (
            url, {
            LaunchMode mode = LaunchMode.platformDefault,
            String? webOnlyWindowName,
          }) async =>
              true,
        );

        final iap = IapKit(
          catalog: catalog,
          backend: backend,
          userIdProvider: () => 'u-web',
          storeBillingClient: noNativeBilling,
          paymentProviders: [paystack],
          defaultPaywallConfig: defaultConfig.copyWith(
            productIds: const ['pro_monthly'],
          ),
          observeAppLifecycle: false,
        );
        addTearDown(iap.dispose);
        await iap.initialize();

        late BuildContext hostContext;
        await tester.pumpWidget(
          _TestWidgetsHost(
            iap: iap,
            child: Builder(
              builder: (c) {
                hostContext = c;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        final showFuture = IapPaywall.show(hostContext);
        await tester.pumpAndSettle();

        expect(find.text('Receipt Email (Paystack)'), findsOneWidget);
        // Submitting without email shows inline validation error.
        await tester.tap(find.text('Subscribe for NGN 5000.00 / month'));
        await tester.pump();
        expect(find.textContaining('valid email'), findsOneWidget);

        // Enter valid email and complete Paystack purchase.
        await tester.ensureVisible(find.byType(EditableText));
        await tester.enterText(find.byType(EditableText), 'buyer@example.com');
        await tester.tap(find.text('Subscribe for NGN 5000.00 / month'));
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pumpAndSettle();

        final result = await showFuture;
        expect(result.status, IapPaywallStatus.purchased);
        expect(result.grantedAccess, isTrue);
        expect(iap.entitlements.value?.isActive('pro'), isTrue);
      },
    );
  });
}

class _TestWidgetsHost extends StatelessWidget {
  const _TestWidgetsHost({required this.iap, required this.child});

  final IapKit iap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return IapKitScope(
      iap: iap,
      child: WidgetsApp(
        color: const Color(0xFFFFFFFF),
        debugShowCheckedModeBanner: false,
        pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
          settings: settings,
          pageBuilder: (c, _, _) => builder(c),
        ),
        home: Center(child: child),
      ),
    );
  }
}

EntitlementSnapshot _proSnapshot(String userId, IapStore store) =>
    EntitlementSnapshot(
      userId: userId,
      entitlements: [
        Entitlement(
          id: 'pro',
          isActive: true,
          state: PurchaseState.active,
          productId: 'pro_monthly',
          store: store,
          expiresAt: DateTime.utc(2027, 1, 10),
          willRenew: true,
        ),
      ],
      balances: const {},
      generatedAt: DateTime.utc(2026, 12, 10),
    );

class _FakeStoreBillingClient implements StoreBillingClient {
  _FakeStoreBillingClient({required this.store});

  @override
  final IapStore? store;

  final StreamController<List<StorePurchaseUpdate>> _controller =
      StreamController<List<StorePurchaseUpdate>>.broadcast();

  List<StoreProduct> products = const [];
  int buyCalls = 0;
  VoidCallback? onRestore;

  void emit(List<StorePurchaseUpdate> updates) {
    _controller.add(updates);
  }

  @override
  Stream<List<StorePurchaseUpdate>> get purchaseStream => _controller.stream;

  @override
  Future<bool> isAvailable() async => store != null;

  @override
  Future<List<StoreProduct>> queryProducts(Set<String> storeProductIds) async => [
        for (final p in products)
          if (storeProductIds.contains(p.storeProductId)) p,
      ];

  @override
  Future<bool> buy({
    required StoreProduct product,
    required ProductType productType,
    required String accountToken,
    String? offerId,
    IapSubscriptionChange? subscriptionChange,
  }) async {
    buyCalls++;
    return true;
  }

  @override
  Future<void> completePurchase(
    StorePurchaseUpdate purchase, {
    required ProductType productType,
  }) async {}

  @override
  Future<void> restorePurchases({required String accountToken}) async {
    onRestore?.call();
  }

  @override
  Future<bool> openManageSubscriptions({
    String? storeProductId,
    String? androidPackageName,
  }) async =>
      true;

  @override
  void dispose() {
    unawaited(_controller.close());
  }
}

class _FakeIapBackend implements IapBackend {
  Future<VerifyPurchaseResponse> Function(VerifyPurchaseRequest req)? onVerify;
  Future<EntitlementSnapshot> Function()? onEntitlements;
  Future<PaystackProductsResponse> Function()? onPaystackProducts;
  Future<PaystackCheckoutResponse> Function(PaystackCheckoutRequest req)?
  onCreateCheckout;
  Future<PaystackManageResponse> Function(PaystackManageRequest req)? onManage;

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(VerifyPurchaseRequest request) =>
      onVerify!.call(request);

  @override
  Future<EntitlementSnapshot> fetchEntitlements() =>
      onEntitlements != null
      ? onEntitlements!()
      : Future.value(EntitlementSnapshot.empty('u1'));

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() =>
      onPaystackProducts != null
      ? onPaystackProducts!()
      : Future.value(const PaystackProductsResponse([]));

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) => onCreateCheckout!(request);

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) => onManage!(request);
}
