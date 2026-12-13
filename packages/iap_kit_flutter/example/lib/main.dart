import 'dart:async';

import 'package:iap_kit_flutter/iap_kit_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  runApp(const IapExampleApp());
}

/// Shared catalog matching the server configuration in README / example servers.
final demoCatalog = ProductCatalog([
  const ProductDefinition(
    id: 'pro_monthly',
    type: ProductType.subscription,
    entitlements: {'pro'},
    appStoreProductId: 'dev.iapkit.pro.monthly',
    googlePlayProductId: 'pro_monthly',
    googlePlayBasePlanIds: {'monthly'},
    paystack: PaystackProductConfig.subscription(planCode: 'PLN_pro_monthly'),
    title: 'Pro Monthly',
  ),
  const ProductDefinition(
    id: 'pro_yearly',
    type: ProductType.subscription,
    entitlements: {'pro'},
    appStoreProductId: 'dev.iapkit.pro.yearly',
    googlePlayProductId: 'pro_yearly',
    googlePlayBasePlanIds: {'yearly'},
    paystack: PaystackProductConfig.subscription(planCode: 'PLN_pro_yearly'),
    title: 'Pro Yearly',
  ),
  const ProductDefinition(
    id: 'pro_lifetime',
    type: ProductType.nonConsumable,
    entitlements: {'pro'},
    appStoreProductId: 'dev.iapkit.pro.lifetime',
    googlePlayProductId: 'pro_lifetime',
    paystack: PaystackProductConfig.oneTime(amount: 14900, currency: 'USD'),
    title: 'Pro Lifetime Unlock',
  ),
  const ProductDefinition(
    id: 'coins_100',
    type: ProductType.consumable,
    credits: CreditGrant(currency: 'coins', amount: 100),
    appStoreProductId: 'dev.iapkit.coins.100',
    googlePlayProductId: 'coins_100',
    paystack: PaystackProductConfig.oneTime(amount: 499, currency: 'USD'),
    title: '100 Coins Pack',
  ),
]);

final demoLegalLinks = IapLegalLinks(
  termsOfServiceUrl: Uri.parse('https://example.com/terms'),
  privacyPolicyUrl: Uri.parse('https://example.com/privacy'),
  eulaUrl: Uri.parse('https://example.com/eula'),
);

final demoPaywallConfig = IapPaywallConfig(
  title: 'Upgrade to Pro',
  subtitle: 'Unlock offline workflows, cloud sync, and priority support.',
  companyOrAppName: 'IAP Kit Demo',
  productIds: const ['pro_monthly', 'pro_yearly', 'pro_lifetime'],
  benefits: const [
    IapBenefit(
      title: 'Offline Mode',
      description: 'Access your projects and edits anywhere without Wi-Fi.',
    ),
    IapBenefit(
      title: 'Cloud Sync Across Devices',
      description: 'Keep state synchronized seamlessly across mobile and web.',
      highlighted: true,
    ),
    IapBenefit(
      title: 'Priority Support',
      description: 'Faster response times directly from the engineering team.',
    ),
  ],
  plans: const {
    'pro_monthly': IapPlanDisplayConfig(
      recommended: true,
      highlights: ['Flexible monthly billing', 'Cancel anytime before renewal'],
    ),
    'pro_yearly': IapPlanDisplayConfig(
      highlights: ['Two+ months free vs. monthly billing', 'Priority onboarding'],
    ),
    'pro_lifetime': IapPlanDisplayConfig(
      badge: 'One-Time',
      highlights: ['Single non-recurring purchase', 'Permanent Pro entitlement'],
    ),
  },
  legalLinks: demoLegalLinks,
);

final coinsPaywallConfig = IapPaywallConfig(
  title: 'Top Up Coins',
  subtitle: 'Instant consumable credit pack synced to your server ledger.',
  companyOrAppName: 'IAP Kit Demo',
  productIds: const ['coins_100'],
  benefits: const [
    IapBenefit(
      title: '100 Server-Credited Coins',
      description: 'Safely credited via server ledger before store consume.',
      highlighted: true,
    ),
  ],
  showRestoreButton: false,
  legalLinks: demoLegalLinks,
);

class IapExampleApp extends StatelessWidget {
  const IapExampleApp({super.key, this.initialUseDemoBackend = true});

  final bool initialUseDemoBackend;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IAP Kit Paywall Demo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1565C0)),
      ),
      home: PaywallDemoScreen(initialUseDemoBackend: initialUseDemoBackend),
    );
  }
}

class PaywallDemoScreen extends StatefulWidget {
  const PaywallDemoScreen({super.key, this.initialUseDemoBackend = true});

  final bool initialUseDemoBackend;

  @override
  State<PaywallDemoScreen> createState() => _PaywallDemoScreenState();
}

class _PaywallDemoScreenState extends State<PaywallDemoScreen> {
  final _baseUrlController = TextEditingController(
    text: 'http://localhost:8080/iap',
  );
  final _emailController = TextEditingController(text: 'demo@example.com');
  final _tokenController = TextEditingController(text: 'demo-jwt-token');

  String? _currentUserId = 'user-1';
  late bool _useDemoBackend = widget.initialUseDemoBackend;

  late _DemoIapBackend _demoBackend;
  HttpIapBackend? _httpBackend;
  late IapKit _iap;

  StreamSubscription<IapPurchaseEvent>? _eventSub;
  List<IapProduct> _products = const [];
  final List<String> _eventLog = [];
  bool _loading = true;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _initControllerSync();
    unawaited(_finishInitAndLoad());
  }

  Future<void> _rebuildController() async {
    setState(() {
      _loading = true;
      _statusMessage = null;
    });
    _initControllerSync();
    await _finishInitAndLoad();
  }

  void _initControllerSync() {
    final oldSub = _eventSub;
    _eventSub = null;
    if (oldSub != null) {
      unawaited(oldSub.cancel());
    }
    _iapIfInitializedDispose();
    _httpBackend?.close();
    _httpBackend = null;

    if (_useDemoBackend) {
      _demoBackend = _DemoIapBackend(() => _currentUserId ?? 'anonymous');
      final paystack = PaystackPaymentProvider(
        backend: _demoBackend,
        checkoutMode: PaystackCheckoutMode.externalBrowser,
        defaultEmailProvider: () => _emailController.text.trim(),
        pollIntervals: const [Duration(milliseconds: 50)],
        urlLauncher: (
          url, {
          LaunchMode mode = LaunchMode.platformDefault,
          String? webOnlyWindowName,
        }) async {
          _appendLog('Simulated launching browser: $url');
          return true;
        },
      );
      _iap = IapKit(
        catalog: demoCatalog,
        backend: _demoBackend,
        userIdProvider: () => _currentUserId,
        userEmailProvider: () => _emailController.text.trim(),
        storeBillingClient: _DemoUnavailableNativeStore(),
        paymentProviders: [paystack],
        defaultPaywallConfig: demoPaywallConfig,
        observeAppLifecycle: false,
      );
    } else {
      final httpBackend = HttpIapBackend(
        baseUri: Uri.parse(_baseUrlController.text.trim()),
        authTokenProvider: () => _tokenController.text.trim(),
      );
      _httpBackend = httpBackend;
      final paystack = PaystackPaymentProvider(
        backend: httpBackend,
        defaultEmailProvider: () => _emailController.text.trim(),
      );
      _iap = IapKit(
        catalog: demoCatalog,
        backend: httpBackend,
        userIdProvider: () => _currentUserId,
        userEmailProvider: () => _emailController.text.trim(),
        paymentProviders: [paystack],
        defaultPaywallConfig: demoPaywallConfig,
      );
    }

    _hasIap = true;
    _eventSub = _iap.events.listen(_onPurchaseEvent);
  }

  Future<void> _finishInitAndLoad() async {
    await _iap.initialize();
    await _loadProducts();
  }

  bool _hasIap = false;

  void _iapIfInitializedDispose() {
    if (_hasIap) {
      _iap.dispose();
      _hasIap = false;
    }
  }

  Future<void> _loadProducts() async {
    try {
      final products = await _iap.loadProducts();
      if (!mounted) return;
      setState(() {
        _products = products;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _statusMessage = 'Failed loading products: $e';
      });
    }
  }

  void _onPurchaseEvent(IapPurchaseEvent event) {
    final msg = switch (event) {
      IapCheckoutLaunched(:final productId, :final reference) =>
        'Checkout launched ($productId, ref=$reference)',
      IapPurchasePending(:final productId, :final message) =>
        'Pending ($productId): ${message ?? 'awaiting confirmation'}',
      IapPurchaseVerified(:final productId, :final isRestore) =>
        '${isRestore ? 'Restored' : 'Verified'}: $productId',
      IapPurchaseOwnedByAnotherUser(:final productId) =>
        'Owned by another account ($productId)',
      IapPurchaseRejected(:final productId, :final errorCode) =>
        'Rejected ($productId): $errorCode',
      IapPurchaseCanceled(:final productId) => 'Canceled ($productId)',
      IapPurchaseError(:final error) => 'Error: $error',
    };
    _appendLog('[${event.store.wireName}] $msg');
  }

  void _appendLog(String line) {
    if (!mounted) return;
    setState(() {
      _eventLog.insert(0, line);
      if (_eventLog.length > 15) {
        _eventLog.removeLast();
      }
      _statusMessage = line;
    });
  }

  Future<void> _switchUser(String? newUser) async {
    setState(() => _currentUserId = newUser);
    try {
      await _iap.onUserChanged(newUser);
      _appendLog(
        newUser == null ? 'Signed out (entitlements cleared)' : 'Switched user to $newUser',
      );
    } catch (e) {
      _appendLog('Account switch failed: $e');
    }
  }

  @override
  void dispose() {
    unawaited(_eventSub?.cancel());
    _iapIfInitializedDispose();
    _httpBackend?.close();
    _baseUrlController.dispose();
    _emailController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return IapKitScope(
      iap: _iap,
      defaultPaywallConfig: demoPaywallConfig,
      child: Builder(
        builder: (scopeContext) {
          return Scaffold(
            appBar: AppBar(
              title: const Text('Flutter IAP Kit Demo'),
              actions: [
                IconButton(
                  tooltip: 'Refresh Entitlements',
                  icon: const Icon(Icons.refresh),
                  onPressed: _currentUserId == null
                      ? null
                      : () async {
                          try {
                            await _iap.refreshEntitlements();
                            _appendLog('Refreshed entitlements from server');
                          } catch (e) {
                            _appendLog('Refresh error: $e');
                          }
                        },
                ),
              ],
            ),
            body: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _buildBackendConfigCard(theme),
                const SizedBox(height: 12),
                _buildEntitlementStatusCard(theme),
                const SizedBox(height: 12),
                _buildCentralizedPaywallCard(scopeContext, theme),
                const SizedBox(height: 12),
                IapEntitlementGate(
                  entitlementId: 'pro',
                  lockedTitle: 'Pro Analytics Locked',
                  lockedDescription:
                      'Subscribe to Pro or restore an active purchase to unlock analytics.',
                  unlockButtonLabel: 'Unlock Pro Analytics',
                  onUnlocked: () =>
                      _appendLog('IapEntitlementGate unlocked Pro Analytics!'),
                  child: const Card(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: Row(
                        children: [
                          Icon(Icons.analytics_outlined),
                          SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Pro Analytics Unlocked',
                                  style: TextStyle(fontWeight: FontWeight.w700),
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'Reactive IapEntitlementGate opened automatically from server entitlements.',
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text('Storefront Products', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_products.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('No products loaded for active store.'),
              ),
            )
          else
            for (final product in _products) _buildProductCard(theme, product),
          const SizedBox(height: 16),
          _buildActionsRow(),
          if (_statusMessage != null) ...[
            const SizedBox(height: 12),
            Card(
              color: theme.colorScheme.secondaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(_statusMessage!),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text('Purchase Event Log', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: _eventLog.isEmpty
                  ? const Text('No events yet.')
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final line in _eventLog)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Text(
                              line,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                      ],
                    ),
            ),
          ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildCentralizedPaywallCard(
    BuildContext scopeContext,
    ThemeData theme,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Centralized Paywall & Feature Gating',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              'Trigger store-compliant paywalls from a single centralized entry point with plans, benefits, trials, and renewal disclosures.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  icon: const Icon(Icons.workspace_premium),
                  label: const Text('Open Gated Pro Feature'),
                  onPressed: () => unawaited(
                    IapPaywall.requireEntitlement(
                      scopeContext,
                      entitlementId: 'pro',
                      onGranted: () =>
                          _appendLog('Unlocked gated Pro feature!'),
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.view_carousel_outlined),
                  label: const Text('Show Pro Paywall'),
                  onPressed: () => unawaited(IapPaywall.show(scopeContext)),
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.monetization_on_outlined),
                  label: const Text('Buy Coins'),
                  onPressed: () => unawaited(
                    IapPaywall.show(
                      scopeContext,
                      config: coinsPaywallConfig,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBackendConfigCard(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Active Store: ${_iap.activeStore?.wireName ?? 'unavailable'}',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: true, label: Text('Local Demo')),
                    ButtonSegment(value: false, label: Text('HTTP Server')),
                  ],
                  selected: {_useDemoBackend},
                  onSelectionChanged: (sel) {
                    setState(() => _useDemoBackend = sel.first);
                    unawaited(_rebuildController());
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('user-1'),
                  selected: _currentUserId == 'user-1',
                  onSelected: (_) => unawaited(_switchUser('user-1')),
                ),
                ChoiceChip(
                  label: const Text('user-2'),
                  selected: _currentUserId == 'user-2',
                  onSelected: (_) => unawaited(_switchUser('user-2')),
                ),
                ChoiceChip(
                  label: const Text('Signed out'),
                  selected: _currentUserId == null,
                  onSelected: (_) => unawaited(_switchUser(null)),
                ),
              ],
            ),
            if (!_useDemoBackend) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _baseUrlController,
                decoration: const InputDecoration(
                  labelText: 'Server Base URL',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _emailController,
                      decoration: const InputDecoration(
                        labelText: 'Customer Email (Paystack)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _tokenController,
                      decoration: const InputDecoration(
                        labelText: 'Bearer JWT',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.tonal(
                  onPressed: () => unawaited(_rebuildController()),
                  child: const Text('Reconnect Server'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEntitlementStatusCard(ThemeData theme) {
    return ValueListenableBuilder<EntitlementSnapshot?>(
      valueListenable: _iap.entitlements,
      builder: (context, snapshot, _) {
        final pro = snapshot?['pro'];
        final coins = snapshot?.balance('coins') ?? 0;
        final isPro = pro?.isActive ?? false;

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Chip(
                      avatar: Icon(
                        isPro ? Icons.verified : Icons.lock_outline,
                        size: 18,
                      ),
                      label: Text(isPro ? 'PRO ACTIVE' : 'FREE TIER'),
                    ),
                    const SizedBox(width: 12),
                    Chip(
                      avatar: const Icon(Icons.monetization_on_outlined, size: 18),
                      label: Text('Coins: $coins'),
                    ),
                    if (_useDemoBackend && coins >= 25) ...[
                      const Spacer(),
                      TextButton(
                        onPressed: () async {
                          _demoBackend.spendDemoCoins(_currentUserId ?? 'u', 25);
                          await _iap.refreshEntitlements();
                          _appendLog('Spent 25 coins on server ledger');
                        },
                        child: const Text('Spend 25'),
                      ),
                    ],
                  ],
                ),
                if (pro != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Product: ${pro.productId} | Store: ${pro.store.wireName} | '
                    'Renew: ${pro.willRenew ? 'Auto' : 'Off'}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildProductCard(ThemeData theme, IapProduct product) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Text(product.title),
        subtitle: Text(
          '${product.type.wireName}'
          '${product.interval != null ? ' • ${product.interval}' : ''}'
          ' • ID: ${product.storeProductId}',
        ),
        trailing: FilledButton(
          onPressed: _currentUserId == null
              ? null
              : () async {
                  try {
                    await _iap.buy(
                      product,
                      email: _emailController.text.trim(),
                    );
                  } catch (e) {
                    _appendLog('Purchase error: $e');
                  }
                },
          child: Text(product.price.isNotEmpty ? product.price : 'Buy'),
        ),
      ),
    );
  }

  Widget _buildActionsRow() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          icon: const Icon(Icons.restore),
          label: const Text('Restore'),
          onPressed: _currentUserId == null
              ? null
              : () async {
                  try {
                    await _iap.restorePurchases();
                    _appendLog('Restore completed');
                  } catch (e) {
                    _appendLog('Restore error: $e');
                  }
                },
        ),
        OutlinedButton.icon(
          icon: const Icon(Icons.manage_accounts),
          label: const Text('Manage Subscription'),
          onPressed: _currentUserId == null
              ? null
              : () async {
                  try {
                    final opened = await _iap.manageSubscriptions();
                    _appendLog(
                      opened
                          ? 'Opened subscription management'
                          : 'No active subscription to manage',
                    );
                  } catch (e) {
                    _appendLog('Manage error: $e');
                  }
                },
        ),
        if (!_iap.usesNativeStore)
          OutlinedButton.icon(
            icon: const Icon(Icons.cancel_outlined),
            label: const Text('Cancel Paystack Renewal'),
            onPressed: _currentUserId == null
                ? null
                : () async {
                    try {
                      final activePro = _iap.entitlements.value?['pro'];
                      if (activePro == null ||
                          activePro.store != IapStore.paystack) {
                        _appendLog('No active Paystack subscription to cancel');
                        return;
                      }
                      await _iap.cancelPaystackSubscription(activePro.productId);
                      _appendLog('Paystack auto-renewal disabled');
                    } catch (e) {
                      _appendLog('Cancel error: $e');
                    }
                  },
          ),
      ],
    );
  }
}

class _DemoUnavailableNativeStore implements StoreBillingClient {
  @override
  IapStore? get store => null;

  @override
  Stream<List<StorePurchaseUpdate>> get purchaseStream =>
      const Stream<List<StorePurchaseUpdate>>.empty();

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<List<StoreProduct>> queryProducts(Set<String> storeProductIds) async =>
      const [];

  @override
  Future<bool> buy({
    required StoreProduct product,
    required ProductType productType,
    required String accountToken,
    String? offerId,
    IapSubscriptionChange? subscriptionChange,
  }) async =>
      false;

  @override
  Future<void> completePurchase(
    StorePurchaseUpdate purchase, {
    required ProductType productType,
  }) async {}

  @override
  Future<void> restorePurchases({required String accountToken}) async {}

  @override
  Future<bool> openManageSubscriptions({
    String? storeProductId,
    String? androidPackageName,
  }) async =>
      false;

  @override
  void dispose() {}
}

class _DemoIapBackend implements IapBackend {
  _DemoIapBackend(this._userIdProvider);

  final String Function() _userIdProvider;
  final Map<String, String> _checkoutProductByRef = {};
  final Map<String, Entitlement> _proByUser = {};
  final Map<String, int> _coinsByUser = {};
  int _seq = 0;

  void spendDemoCoins(String userId, int amount) {
    final cur = _coinsByUser[userId] ?? 0;
    if (cur >= amount) {
      _coinsByUser[userId] = cur - amount;
    }
  }

  @override
  Future<PaystackProductsResponse> fetchPaystackProducts() async =>
      const PaystackProductsResponse([
        PaystackProductInfo(
          productId: 'pro_monthly',
          amount: 999,
          currency: 'USD',
          interval: 'monthly',
          name: 'Pro Monthly',
        ),
        PaystackProductInfo(
          productId: 'pro_yearly',
          amount: 8999,
          currency: 'USD',
          interval: 'annually',
          name: 'Pro Yearly',
        ),
        PaystackProductInfo(
          productId: 'pro_lifetime',
          amount: 14900,
          currency: 'USD',
          name: 'Pro Lifetime Unlock',
        ),
        PaystackProductInfo(
          productId: 'coins_100',
          amount: 499,
          currency: 'USD',
          name: '100 Coins Pack',
        ),
      ]);

  @override
  Future<PaystackCheckoutResponse> createPaystackCheckout(
    PaystackCheckoutRequest request,
  ) async {
    _seq++;
    final ref = 'demo_ref_$_seq';
    _checkoutProductByRef[ref] = request.productId;
    return PaystackCheckoutResponse(
      authorizationUrl: 'https://checkout.paystack.com/$ref',
      accessCode: 'demo_acc_$_seq',
      reference: ref,
    );
  }

  @override
  Future<VerifyPurchaseResponse> verifyPurchase(
    VerifyPurchaseRequest request,
  ) async {
    final userId = _userIdProvider();
    final productId =
        _checkoutProductByRef[request.verificationData] ??
        request.storeProductId;
    final def = demoCatalog.byId(productId);
    if (def != null) {
      if (def.type == ProductType.consumable && def.credits != null) {
        _coinsByUser[userId] =
            (_coinsByUser[userId] ?? 0) + def.credits!.amount;
      } else {
        _proByUser[userId] = Entitlement(
          id: 'pro',
          isActive: true,
          state: PurchaseState.active,
          productId: def.id,
          store: IapStore.paystack,
          expiresAt: def.type == ProductType.subscription
              ? DateTime.now().toUtc().add(const Duration(days: 30))
              : null,
          willRenew: def.type == ProductType.subscription,
          purchasedAt: DateTime.now().toUtc(),
        );
      }
    }
    return VerifyPurchaseResponse(
      outcome: VerificationOutcome.verified,
      finishTransaction: true,
      productId: productId,
      entitlements: _snapshotFor(userId),
    );
  }

  @override
  Future<EntitlementSnapshot> fetchEntitlements() async =>
      _snapshotFor(_userIdProvider());

  @override
  Future<PaystackManageResponse> managePaystackSubscription(
    PaystackManageRequest request,
  ) async {
    final userId = _userIdProvider();
    final current = _proByUser[userId];
    if (request.cancel && current != null) {
      _proByUser[userId] = Entitlement(
        id: current.id,
        isActive: current.isActive,
        state: current.state,
        productId: current.productId,
        store: current.store,
        expiresAt: current.expiresAt,
        willRenew: false,
        purchasedAt: current.purchasedAt,
      );
    }
    return PaystackManageResponse(
      manageUrl: request.cancel
          ? null
          : 'https://paystack.com/manage/demo_${request.productId}',
      entitlements: _snapshotFor(userId),
    );
  }

  EntitlementSnapshot _snapshotFor(String userId) {
    final pro = _proByUser[userId];
    final coins = _coinsByUser[userId] ?? 0;
    return EntitlementSnapshot(
      userId: userId,
      entitlements: [?pro],
      balances: coins > 0 ? {'coins': coins} : const {},
      generatedAt: DateTime.now().toUtc(),
    );
  }
}
