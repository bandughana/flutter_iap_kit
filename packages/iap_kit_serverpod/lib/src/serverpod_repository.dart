import 'dart:convert';

import 'package:iap_kit_postgres/iap_kit_postgres.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:meta/meta.dart';
import 'package:serverpod/serverpod.dart';

/// Internal database runner abstraction so [ServerpodIapRepository] can execute
/// against a Serverpod [Session] factory or an injected runner in tests.
@visibleForTesting
abstract interface class ServerpodDbRunner {
  /// Runs [fn] outside an explicit transaction block.
  Future<T> run<T>(Future<T> Function(ServerpodDbSession db) fn);

  /// Runs [fn] inside an atomic SQL transaction.
  Future<T> runTx<T>(Future<T> Function(ServerpodDbSession tx) fn);
}

/// Internal SQL execution surface backed by Serverpod's [Database].
@visibleForTesting
abstract interface class ServerpodDbSession {
  /// Executes a SQL query returning result rows as column lists.
  Future<List<List<Object?>>> query(
    String sql, {
    Map<String, Object?> parameters = const {},
  });

  /// Executes a SQL statement returning the affected row count.
  Future<int> execute(
    String sql, {
    Map<String, Object?> parameters = const {},
  });
}

class _SessionFactoryDbRunner implements ServerpodDbRunner {
  _SessionFactoryDbRunner(this._openSession);

  final Future<Session> Function() _openSession;

  @override
  Future<T> run<T>(Future<T> Function(ServerpodDbSession db) fn) async {
    final session = await _openSession();
    try {
      return await fn(_ServerpodSessionDb(session.db, null));
    } finally {
      await session.close();
    }
  }

  @override
  Future<T> runTx<T>(Future<T> Function(ServerpodDbSession tx) fn) async {
    final session = await _openSession();
    try {
      return await session.db.transaction(
        (tx) => fn(_ServerpodSessionDb(session.db, tx)),
      );
    } finally {
      await session.close();
    }
  }
}

class _ExistingSessionDbRunner implements ServerpodDbRunner {
  _ExistingSessionDbRunner(this._session);

  final Session _session;

  @override
  Future<T> run<T>(Future<T> Function(ServerpodDbSession db) fn) {
    return fn(_ServerpodSessionDb(_session.db, null));
  }

  @override
  Future<T> runTx<T>(Future<T> Function(ServerpodDbSession tx) fn) {
    return _session.db.transaction(
      (tx) => fn(_ServerpodSessionDb(_session.db, tx)),
    );
  }
}

class _ServerpodSessionDb implements ServerpodDbSession {
  _ServerpodSessionDb(this._db, this._tx);

  final Database _db;
  final Transaction? _tx;

  @override
  Future<List<List<Object?>>> query(
    String sql, {
    Map<String, Object?> parameters = const {},
  }) async {
    final result = await _db.unsafeQuery(
      sql,
      transaction: _tx,
      parameters: parameters.isEmpty ? null : QueryParameters.named(parameters),
    );
    return [for (final row in result) row.cast<Object?>()];
  }

  @override
  Future<int> execute(
    String sql, {
    Map<String, Object?> parameters = const {},
  }) {
    return _db.unsafeExecute(
      sql,
      transaction: _tx,
      parameters: parameters.isEmpty ? null : QueryParameters.named(parameters),
    );
  }
}

/// PostgreSQL-backed [IapRepository] executing through Serverpod's [Database].
///
/// Shares the exact table layout defined by [IapPostgresSchema] from
/// `package:iap_kit_postgres`.
///
/// Typically constructed once with a session factory so each repository call
/// opens a short-lived Serverpod [Session] and closes it in `finally`:
/// ```dart
/// final repo = ServerpodIapRepository(() => pod.createSession());
/// await repo.migrate();
/// ```
class ServerpodIapRepository implements IapRepository {
  /// Creates a repository backed by [openSession], which is called per operation
  /// and closed in a `finally` block.
  ServerpodIapRepository(
    Future<Session> Function() openSession, {
    IapPostgresSchema? schema,
  }) : _runner = _SessionFactoryDbRunner(openSession),
       schema = schema ?? IapPostgresSchema();

  /// Creates a repository bound to an already-open Serverpod [session] without
  /// closing it when operations finish.
  ServerpodIapRepository.forSession(
    Session session, {
    IapPostgresSchema? schema,
  }) : _runner = _ExistingSessionDbRunner(session),
       schema = schema ?? IapPostgresSchema();

  /// Creates a repository using a custom [ServerpodDbRunner] for tests.
  @visibleForTesting
  ServerpodIapRepository.withRunner(
    this._runner, {
    IapPostgresSchema? schema,
  }) : schema = schema ?? IapPostgresSchema();

  final ServerpodDbRunner _runner;

  /// PostgreSQL schema and table names shared with `iap_kit_postgres`.
  final IapPostgresSchema schema;

  /// Creates all `iap_kit` tables and indexes if they do not already exist.
  Future<void> migrate() async {
    await _runner.runTx((tx) async {
      for (final stmt in schema.statements) {
        await tx.execute(stmt);
      }
    });
  }

  @override
  Future<PurchaseRecord?> findPurchase(String key) async {
    final res = await _runner.run(
      (db) => db.query(
        'SELECT record FROM ${schema.purchasesTable} WHERE key = @key:text',
        parameters: {'key': key},
      ),
    );
    if (res.isEmpty) return null;
    return _decodePurchase(res.first[0]);
  }

  @override
  Future<PurchaseRecord?> findPurchaseByAnyKey(Iterable<String> keys) async {
    final list = keys.toSet().toList();
    if (list.isEmpty) return null;
    final res = await _runner.run(
      (db) => db.query(
        'SELECT p.record '
        'FROM ${schema.purchaseKeysTable} k '
        'JOIN ${schema.purchasesTable} p ON p.key = k.purchase_key '
        'WHERE k.alias = ANY(@keys:_text) '
        'LIMIT 1',
        parameters: {'keys': list},
      ),
    );
    if (res.isEmpty) return null;
    return _decodePurchase(res.first[0]);
  }

  @override
  Future<List<PurchaseRecord>> purchasesForUser(String userId) async {
    final res = await _runner.run(
      (db) => db.query(
        'SELECT record FROM ${schema.purchasesTable} '
        'WHERE user_id = @user_id:text '
        'ORDER BY updated_at DESC',
        parameters: {'user_id': userId},
      ),
    );
    return [for (final row in res) _decodePurchase(row[0])];
  }

  @override
  Future<void> upsertPurchase(PurchaseRecord record) async {
    final recordJson = jsonEncode(record.toJson());
    final aliases = record.allKeys.toList();
    await _runner.runTx((tx) async {
      await tx.execute(
        'INSERT INTO ${schema.purchasesTable} '
        '(key, user_id, store, product_id, state, expires_at, updated_at, record) '
        'VALUES ('
        '@key:text, @user_id:text, @store:text, @product_id:text, '
        '@state:text, @expires_at:timestamptz, @updated_at:timestamptz, '
        'CAST(@record:text AS jsonb)'
        ') '
        'ON CONFLICT (key) DO UPDATE SET '
        'user_id = EXCLUDED.user_id, '
        'store = EXCLUDED.store, '
        'product_id = EXCLUDED.product_id, '
        'state = EXCLUDED.state, '
        'expires_at = EXCLUDED.expires_at, '
        'updated_at = EXCLUDED.updated_at, '
        'record = EXCLUDED.record',
        parameters: {
          'key': record.key,
          'user_id': record.userId,
          'store': record.store.wireName,
          'product_id': record.productId,
          'state': record.state.wireName,
          'expires_at': record.expiresAt?.toUtc(),
          'updated_at': record.updatedAt.toUtc(),
          'record': recordJson,
        },
      );

      await tx.execute(
        'DELETE FROM ${schema.purchaseKeysTable} '
        'WHERE purchase_key = @key:text AND NOT (alias = ANY(@aliases:_text))',
        parameters: {'key': record.key, 'aliases': aliases},
      );

      for (final alias in aliases) {
        await tx.execute(
          'INSERT INTO ${schema.purchaseKeysTable} (alias, purchase_key) '
          'VALUES (@alias:text, @key:text) '
          'ON CONFLICT (alias) DO UPDATE SET purchase_key = EXCLUDED.purchase_key',
          parameters: {'alias': alias, 'key': record.key},
        );
      }
    });
  }

  @override
  Future<bool> applyLedgerEntry(
    LedgerEntry entry, {
    bool allowNegativeBalance = false,
  }) {
    return _runner.runTx((tx) async {
      final inserted = await tx.query(
        'INSERT INTO ${schema.ledgerTable} '
        '(id, user_id, currency, amount, created_at, reason, purchase_key) '
        'VALUES ('
        '@id:text, @user_id:text, @currency:text, @amount:int8, '
        '@created_at:timestamptz, @reason:text, @purchase_key:text'
        ') '
        'ON CONFLICT (id) DO NOTHING RETURNING id',
        parameters: {
          'id': entry.id,
          'user_id': entry.userId,
          'currency': entry.currency,
          'amount': entry.amount,
          'created_at': entry.createdAt.toUtc(),
          'reason': entry.reason,
          'purchase_key': entry.purchaseKey,
        },
      );

      if (inserted.isEmpty) {
        return false;
      }

      await tx.execute(
        'INSERT INTO ${schema.balancesTable} (user_id, currency, balance) '
        'VALUES (@user_id:text, @currency:text, 0) '
        'ON CONFLICT (user_id, currency) DO NOTHING',
        parameters: {'user_id': entry.userId, 'currency': entry.currency},
      );

      final balRow = await tx.query(
        'SELECT balance FROM ${schema.balancesTable} '
        'WHERE user_id = @user_id:text AND currency = @currency:text '
        'FOR UPDATE',
        parameters: {'user_id': entry.userId, 'currency': entry.currency},
      );
      final current = (balRow.first[0] as num).toInt();
      final next = current + entry.amount;
      if (next < 0 && !allowNegativeBalance) {
        throw InsufficientCreditsException(
          entry.currency,
          current,
          -entry.amount,
        );
      }

      await tx.execute(
        'UPDATE ${schema.balancesTable} SET balance = @next:int8 '
        'WHERE user_id = @user_id:text AND currency = @currency:text',
        parameters: {
          'next': next,
          'user_id': entry.userId,
          'currency': entry.currency,
        },
      );

      return true;
    });
  }

  @override
  Future<Map<String, int>> balances(String userId) async {
    final res = await _runner.run(
      (db) => db.query(
        'SELECT currency, balance FROM ${schema.balancesTable} '
        'WHERE user_id = @user_id:text',
        parameters: {'user_id': userId},
      ),
    );
    return {
      for (final row in res) row[0] as String: (row[1] as num).toInt(),
    };
  }

  @override
  Future<bool> isEventProcessed(String eventId) async {
    final res = await _runner.run(
      (db) => db.query(
        'SELECT 1 FROM ${schema.eventsTable} WHERE event_id = @id:text',
        parameters: {'id': eventId},
      ),
    );
    return res.isNotEmpty;
  }

  @override
  Future<bool> tryMarkEventProcessed(String eventId, {String? type}) async {
    final res = await _runner.run(
      (db) => db.query(
        'INSERT INTO ${schema.eventsTable} (event_id, type) '
        'VALUES (@id:text, @type:text) '
        'ON CONFLICT (event_id) DO NOTHING RETURNING event_id',
        parameters: {'id': eventId, 'type': type},
      ),
    );
    return res.isNotEmpty;
  }

  @override
  Future<void> saveCheckoutSession(CheckoutSession session) async {
    await _runner.run(
      (db) => db.execute(
        'INSERT INTO ${schema.checkoutsTable} '
        '(reference, user_id, created_at, session) '
        'VALUES (@ref:text, @user_id:text, @created_at:timestamptz, CAST(@session:text AS jsonb)) '
        'ON CONFLICT (reference) DO UPDATE SET '
        'user_id = EXCLUDED.user_id, '
        'created_at = EXCLUDED.created_at, '
        'session = EXCLUDED.session',
        parameters: {
          'ref': session.reference,
          'user_id': session.userId,
          'created_at': session.createdAt.toUtc(),
          'session': jsonEncode(session.toJson()),
        },
      ),
    );
  }

  @override
  Future<CheckoutSession?> findCheckoutSession(String reference) async {
    final res = await _runner.run(
      (db) => db.query(
        'SELECT session FROM ${schema.checkoutsTable} WHERE reference = @ref:text',
        parameters: {'ref': reference},
      ),
    );
    if (res.isEmpty) return null;
    return CheckoutSession.fromJson(_decodeJsonMap(res.first[0]));
  }

  static PurchaseRecord _decodePurchase(Object? raw) =>
      PurchaseRecord.fromJson(_decodeJsonMap(raw));

  static Map<String, Object?> _decodeJsonMap(Object? raw) {
    final decoded = raw is String ? jsonDecode(raw) : raw;
    return (decoded as Map).cast<String, Object?>();
  }
}
