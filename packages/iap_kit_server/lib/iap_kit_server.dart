/// Framework-agnostic iap_kit backend.
///
/// ```dart
/// final service = IapService(
///   catalog: catalog,
///   repository: InMemoryIapRepository(),
///   appStore: AppStoreModule(...),
///   googlePlay: GooglePlayModule(...),
///   paystack: PaystackModule(...),
/// );
/// final handler = IapHttpHandler(service, authenticate: myAuth);
/// ```
library;

export 'package:iap_kit_core/iap_kit_core.dart';

export 'src/core/entitlement_engine.dart';
export 'src/core/http_handler.dart';
export 'src/core/iap_service.dart';
export 'src/core/ports.dart';
export 'src/model/records.dart';
export 'src/repository/iap_repository.dart';

export 'src/apple/apple.dart';
export 'src/google/google.dart';
export 'src/paystack/paystack.dart';
