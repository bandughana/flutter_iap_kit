import 'package:meta/meta.dart';

import 'store.dart';

/// Kind of product, mirroring the store product taxonomies.
enum ProductType {
  /// Can be bought repeatedly; grants ledger credits (e.g. coins).
  /// App Store "Consumable", Play one-time product (consumed),
  /// Paystack one-time charge.
  consumable('consumable'),

  /// Bought once, owned forever (until refunded/revoked).
  /// App Store "Non-Consumable", Play one-time product (acknowledged, never
  /// consumed), Paystack one-time charge.
  nonConsumable('non_consumable'),

  /// Auto-renewing subscription. App Store "Auto-Renewable Subscription",
  /// Play subscription (base plan / offers), Paystack plan subscription.
  subscription('subscription');

  const ProductType(this.wireName);
  final String wireName;

  static ProductType fromWire(String value) => ProductType.values.firstWhere(
    (t) => t.wireName == value,
    orElse: () => throw FormatException('Unknown ProductType "$value"'),
  );
}

/// Paystack-specific configuration for a product.
@immutable
class PaystackProductConfig {
  const PaystackProductConfig.subscription({
    required String this.planCode,
    this.subaccount,
    this.splitCode,
    this.transactionCharge,
    this.bearer,
  }) : assert(
         subaccount == null || splitCode == null,
         'Cannot specify both subaccount and splitCode.',
       ),
       assert(
         transactionCharge == null || transactionCharge >= 0,
         'transactionCharge must be non-negative.',
       ),
       assert(
         bearer == null || bearer == 'account' || bearer == 'subaccount',
         'bearer must be "account" or "subaccount".',
       ),
       amount = null,
       currency = null;

  /// [amount] is in the currency's lowest denomination (kobo, pesewas, cents).
  const PaystackProductConfig.oneTime({
    required int this.amount,
    required String this.currency,
    this.subaccount,
    this.splitCode,
    this.transactionCharge,
    this.bearer,
  }) : assert(
         subaccount == null || splitCode == null,
         'Cannot specify both subaccount and splitCode.',
       ),
       assert(
         transactionCharge == null || transactionCharge >= 0,
         'transactionCharge must be non-negative.',
       ),
       assert(
         bearer == null || bearer == 'account' || bearer == 'subaccount',
         'bearer must be "account" or "subaccount".',
       ),
       planCode = null;

  /// Paystack plan code (`PLN_xxx`) – required for subscriptions. Price,
  /// currency and interval come from the plan on Paystack (authoritative).
  final String? planCode;

  /// Amount for one-time payments, lowest currency unit.
  final int? amount;

  /// ISO 4217 currency code (NGN, GHS, ZAR, KES, USD...).
  final String? currency;

  /// Optional Paystack subaccount code (`ACCT_xxx`) to route payments to.
  final String? subaccount;

  /// Optional Paystack transaction split code (`SPL_xxx`) for multi-subaccount splits.
  final String? splitCode;

  /// Optional flat fee (lowest currency unit) sent to the main account,
  /// overriding the subaccount's default percentage split.
  final int? transactionCharge;

  /// Who bears Paystack transaction charges when using [subaccount]:
  /// `'account'` or `'subaccount'`.
  final String? bearer;

  Map<String, Object?> toJson() => {
    if (planCode != null) 'plan_code': planCode,
    if (amount != null) 'amount': amount,
    if (currency != null) 'currency': currency,
    if (subaccount != null) 'subaccount': subaccount,
    if (splitCode != null) 'split_code': splitCode,
    if (transactionCharge != null) 'transaction_charge': transactionCharge,
    if (bearer != null) 'bearer': bearer,
  };

  factory PaystackProductConfig.fromJson(Map<String, Object?> json) {
    final plan = json['plan_code'] as String?;
    final subaccount = json['subaccount'] as String?;
    final splitCode = json['split_code'] as String?;
    final transactionCharge = (json['transaction_charge'] as num?)?.toInt();
    final bearer = json['bearer'] as String?;
    if (plan != null) {
      return PaystackProductConfig.subscription(
        planCode: plan,
        subaccount: subaccount,
        splitCode: splitCode,
        transactionCharge: transactionCharge,
        bearer: bearer,
      );
    }
    return PaystackProductConfig.oneTime(
      amount: (json['amount'] as num).toInt(),
      currency: json['currency'] as String,
      subaccount: subaccount,
      splitCode: splitCode,
      transactionCharge: transactionCharge,
      bearer: bearer,
    );
  }
}

/// A product as defined by *your app*, mapped to each store's identifiers.
///
/// The same catalog is shared by the Flutter client (to query/buy) and by the
/// server (to map store product ids back to entitlements). The server is the
/// only party that grants anything.
@immutable
class ProductDefinition {
  const ProductDefinition({
    required this.id,
    required this.type,
    this.entitlements = const {},
    this.credits,
    this.appStoreProductId,
    this.googlePlayProductId,
    this.googlePlayBasePlanIds = const {},
    this.paystack,
    this.title,
  }) : assert(
         type != ProductType.consumable || credits != null,
         'Consumables must declare credits',
       );

  /// Your stable, store-independent id (e.g. `pro_monthly`).
  final String id;
  final ProductType type;

  /// Entitlement ids unlocked by owning this product (non-consumables and
  /// subscriptions), e.g. `{'pro'}`.
  final Set<String> entitlements;

  /// Credits granted per unit purchased (consumables only).
  final CreditGrant? credits;

  /// App Store Connect product id.
  final String? appStoreProductId;

  /// Google Play product id (one-time product id or subscription id).
  final String? googlePlayProductId;

  /// Optional allow-list of Play base plan ids for subscriptions. Empty means
  /// any base plan of [googlePlayProductId] is accepted.
  final Set<String> googlePlayBasePlanIds;

  final PaystackProductConfig? paystack;

  /// Optional human readable fallback title.
  final String? title;

  /// The identifier for [store], or null when not sold there.
  String? storeProductId(IapStore store) => switch (store) {
    IapStore.appStore => appStoreProductId,
    IapStore.googlePlay => googlePlayProductId,
    IapStore.paystack => paystack == null ? null : id,
  };

  bool isAvailableOn(IapStore store) => storeProductId(store) != null;

  Map<String, Object?> toJson() => {
    'id': id,
    'type': type.wireName,
    'entitlements': entitlements.toList(),
    if (credits != null) 'credits': credits!.toJson(),
    if (appStoreProductId != null) 'app_store_product_id': appStoreProductId,
    if (googlePlayProductId != null)
      'google_play_product_id': googlePlayProductId,
    if (googlePlayBasePlanIds.isNotEmpty)
      'google_play_base_plan_ids': googlePlayBasePlanIds.toList(),
    if (paystack != null) 'paystack': paystack!.toJson(),
    if (title != null) 'title': title,
  };

  factory ProductDefinition.fromJson(Map<String, Object?> json) =>
      ProductDefinition(
        id: json['id'] as String,
        type: ProductType.fromWire(json['type'] as String),
        entitlements: {
          ...((json['entitlements'] as List?) ?? const []).cast<String>(),
        },
        credits: json['credits'] == null
            ? null
            : CreditGrant.fromJson(
                (json['credits'] as Map).cast<String, Object?>(),
              ),
        appStoreProductId: json['app_store_product_id'] as String?,
        googlePlayProductId: json['google_play_product_id'] as String?,
        googlePlayBasePlanIds: {
          ...((json['google_play_base_plan_ids'] as List?) ?? const [])
              .cast<String>(),
        },
        paystack: json['paystack'] == null
            ? null
            : PaystackProductConfig.fromJson(
                (json['paystack'] as Map).cast<String, Object?>(),
              ),
        title: json['title'] as String?,
      );
}

/// Credits granted by a consumable, e.g. 100 `coins`.
@immutable
class CreditGrant {
  const CreditGrant({required this.currency, required this.amount})
    : assert(amount > 0);

  /// Ledger key, e.g. `coins`, `gems`, `ai_tokens`.
  final String currency;
  final int amount;

  Map<String, Object?> toJson() => {'currency': currency, 'amount': amount};
  factory CreditGrant.fromJson(Map<String, Object?> json) => CreditGrant(
    currency: json['currency'] as String,
    amount: (json['amount'] as num).toInt(),
  );
}

/// The full set of products your app sells.
@immutable
class ProductCatalog {
  ProductCatalog(Iterable<ProductDefinition> products)
    : products = List.unmodifiable(products) {
    final ids = <String>{};
    final keys = <String>{};
    for (final p in this.products) {
      if (!ids.add(p.id)) {
        throw ArgumentError('Duplicate product id "${p.id}"');
      }
      for (final store in IapStore.values) {
        final sid = p.storeProductId(store);
        if (sid != null && !keys.add('${store.wireName}:$sid')) {
          throw ArgumentError(
            'Duplicate ${store.wireName} product id "$sid" in catalog',
          );
        }
      }
    }
  }

  final List<ProductDefinition> products;

  ProductDefinition? byId(String id) {
    for (final p in products) {
      if (p.id == id) return p;
    }
    return null;
  }

  ProductDefinition? byStoreProductId(IapStore store, String storeProductId) {
    for (final p in products) {
      if (p.storeProductId(store) == storeProductId) return p;
    }
    return null;
  }

  ProductDefinition? byPaystackPlanCode(String planCode) {
    for (final p in products) {
      if (p.paystack?.planCode == planCode) return p;
    }
    return null;
  }

  Iterable<ProductDefinition> forStore(IapStore store) =>
      products.where((p) => p.isAvailableOn(store));

  List<Map<String, Object?>> toJson() =>
      [for (final p in products) p.toJson()];

  factory ProductCatalog.fromJson(List<Object?> json) => ProductCatalog([
    for (final p in json)
      ProductDefinition.fromJson((p as Map).cast<String, Object?>()),
  ]);
}
