/// PostgreSQL DDL and identifier helpers for `iap_kit`.
///
/// Exported separately so both `iap_kit_postgres` and `iap_kit_serverpod`
/// (including Serverpod migration files) share the exact same schema.
class IapPostgresSchema {
  IapPostgresSchema({this.schema = 'public', this.tablePrefix = 'iap_'}) {
    _validateIdentifier(schema, 'schema');
    _validateIdentifier(tablePrefix, 'tablePrefix');
  }

  final String schema;
  final String tablePrefix;

  static final _identRegex = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

  static void _validateIdentifier(String value, String name) {
    if (!_identRegex.hasMatch(value)) {
      throw ArgumentError.value(
        value,
        name,
        'Must match ^[a-zA-Z_][a-zA-Z0-9_]*\$',
      );
    }
  }

  String _q(String table) => '"$schema"."$tablePrefix$table"';
  String _idx(String suffix) => '"$tablePrefix$suffix"';

  String get purchasesTable => _q('purchases');
  String get purchaseKeysTable => _q('purchase_keys');
  String get ledgerTable => _q('ledger');
  String get balancesTable => _q('balances');
  String get eventsTable => _q('events');
  String get checkoutsTable => _q('checkouts');

  /// Ordered, idempotent DDL statements (`CREATE TABLE IF NOT EXISTS` /
  /// `CREATE INDEX IF NOT EXISTS`).
  List<String> get statements => [
    '''
CREATE TABLE IF NOT EXISTS $purchasesTable (
  key TEXT PRIMARY KEY,
  user_id TEXT NULL,
  store TEXT NOT NULL,
  product_id TEXT NOT NULL,
  state TEXT NOT NULL,
  expires_at TIMESTAMPTZ NULL,
  updated_at TIMESTAMPTZ NOT NULL,
  record JSONB NOT NULL
)''',
    '''
CREATE INDEX IF NOT EXISTS ${_idx('purchases_user_id_idx')}
  ON $purchasesTable (user_id)
  WHERE user_id IS NOT NULL''',
    '''
CREATE TABLE IF NOT EXISTS $purchaseKeysTable (
  alias TEXT PRIMARY KEY,
  purchase_key TEXT NOT NULL REFERENCES $purchasesTable(key) ON DELETE CASCADE
)''',
    '''
CREATE INDEX IF NOT EXISTS ${_idx('purchase_keys_purchase_key_idx')}
  ON $purchaseKeysTable (purchase_key)''',
    '''
CREATE TABLE IF NOT EXISTS $ledgerTable (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL,
  currency TEXT NOT NULL,
  amount BIGINT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL,
  reason TEXT NOT NULL,
  purchase_key TEXT NULL
)''',
    '''
CREATE INDEX IF NOT EXISTS ${_idx('ledger_user_currency_idx')}
  ON $ledgerTable (user_id, currency, created_at DESC)''',
    '''
CREATE TABLE IF NOT EXISTS $balancesTable (
  user_id TEXT NOT NULL,
  currency TEXT NOT NULL,
  balance BIGINT NOT NULL,
  PRIMARY KEY (user_id, currency)
)''',
    '''
CREATE TABLE IF NOT EXISTS $eventsTable (
  event_id TEXT PRIMARY KEY,
  type TEXT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
)''',
    '''
CREATE TABLE IF NOT EXISTS $checkoutsTable (
  reference TEXT PRIMARY KEY,
  user_id TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL,
  session JSONB NOT NULL
)''',
  ];

  /// Single SQL script concatenating all [statements] (ready to paste into
  /// a SQL migration file).
  String get ddl => '${statements.join(';\n\n')};\n';
}
