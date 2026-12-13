# iap_kit_firestore

Server-side Firestore persistence adapter (`FirestoreIapRepository`) for `iap_kit_server` using `package:google_cloud_firestore`.

## Setup

```dart
import 'package:google_cloud_firestore/google_cloud_firestore.dart';
import 'package:iap_kit_firestore/iap_kit_firestore.dart';

final firestore = Firestore(); // uses ADC or FIRESTORE_EMULATOR_HOST
final repo = FirestoreIapRepository(
  firestore,
  collectionPrefix: 'iap_',
  eventTtl: const Duration(days: 30),
);
```

## Collections

With default `collectionPrefix: 'iap_'`:

- `iap_purchases` — keyed by SHA-256 of `PurchaseRecord.key`, indexed by `user_id` and `all_keys` (array).
- `iap_ledger` — immutable credit movements keyed by SHA-256 of `LedgerEntry.id`.
- `iap_balances` — per-user balances map updated transactionally alongside `iap_ledger`.
- `iap_events` — deduplicated webhook event markers with optional `expire_at` Timestamp.
- `iap_checkouts` — server-created Paystack checkout sessions.

## Indexes & TTL

- All queries (`user_id == ...` and `all_keys array-contains-any ...`) use single-field indexes, which Firestore creates automatically. No composite indexes are required.
- Enable a **Firestore TTL Policy** on collection `iap_events` for field `expire_at` so processed webhook markers are automatically garbage-collected after `eventTtl` (default 30 days).

## Testing

Unit tests run against an in-memory transactional driver by default. Set `FIRESTORE_EMULATOR_HOST=127.0.0.1:8080` to also run the emulator integration suite:

```bash
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 dart test
```
