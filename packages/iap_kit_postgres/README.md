# iap_kit_postgres

PostgreSQL persistence adapter (`PostgresIapRepository`) for `iap_kit_server`, backed by `package:postgres` v3.

## Setup

```dart
import 'package:iap_kit_postgres/iap_kit_postgres.dart';
import 'package:postgres/postgres.dart';

final pool = Pool.withUrl(Platform.environment['DATABASE_URL']!);
final repo = PostgresIapRepository(
  pool,
  schema: IapPostgresSchema(schema: 'public', tablePrefix: 'iap_'),
);
await repo.migrate();
```

Or paste `IapPostgresSchema().ddl` into your migration tool.

## Features

- Transactional `upsertPurchase` + `purchase_keys` alias table (`findPurchaseByAnyKey`).
- Atomic, idempotent `applyLedgerEntry` using `INSERT ... ON CONFLICT DO NOTHING` + `SELECT ... FOR UPDATE` on the user's balance row (rolls back cleanly on `InsufficientCreditsException`).
- Atomic `tryMarkEventProcessed` using `INSERT ... ON CONFLICT DO NOTHING RETURNING`.

## Testing

Set `IAP_KIT_PG_URL` to a PostgreSQL instance URL to run the integration suite:

```bash
IAP_KIT_PG_URL=postgres://postgres:postgres@127.0.0.1:5432/postgres dart test
```
