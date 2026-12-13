/// The payment channel a purchase was made through.
enum IapStore {
  /// Apple App Store (StoreKit) – iOS, iPadOS, macOS (native IAP).
  appStore('app_store'),

  /// Google Play Billing – Android.
  googlePlay('google_play'),

  /// Paystack – web and desktop (and any platform where store billing
  /// is not required/allowed).
  paystack('paystack');

  const IapStore(this.wireName);

  /// Stable identifier used on the wire and in storage.
  final String wireName;

  static IapStore fromWire(String value) => IapStore.values.firstWhere(
    (s) => s.wireName == value,
    orElse: () => throw FormatException('Unknown IapStore "$value"'),
  );

  /// Whether this is a platform store governed by Apple/Google rules.
  bool get isPlatformStore => this != IapStore.paystack;
}
