# iap_kit_relic

Relic 2 adapter for `iap_kit_server`.

## Usage

```dart
import 'dart:io';
import 'package:iap_kit_relic/iap_kit_relic.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:relic/relic.dart';

Future<void> main() async {
  final service = IapService(
    catalog: catalog,
    repository: repository,
    appStore: appStore,
    googlePlay: googlePlay,
    paystack: paystack,
  );

  final iapHandler = IapHttpHandler(
    service,
    authenticate: bearerTokenAuthenticator((token) => verifyMyJwt(token)),
  );

  final app = RelicApp()..mountIapKit(iapHandler, prefix: '/iap');
  await app.serve(address: InternetAddress.anyIPv4, port: 8080);
}
```

## Notes

- Raw body bytes are read directly from `Request.read()` without JSON re-encoding so Paystack `x-paystack-signature` HMAC checks and Apple/Google webhooks receive the exact bytes on the wire.
- See [example/server.dart](example/server.dart) for a complete runnable server.
