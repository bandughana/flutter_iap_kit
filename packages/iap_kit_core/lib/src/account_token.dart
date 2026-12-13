import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Derives the opaque, stable per-user account token that is attached to
/// every store purchase and later checked by the server.
///
/// * iOS (StoreKit 2): sent as `appAccountToken`, which **must be a UUID**.
/// * Android (Play Billing): sent as `obfuscatedAccountId` (max 64 chars,
///   must not contain PII – a hashed UUID satisfies this).
///
/// `in_app_purchase` maps `PurchaseParam.applicationUserName` to both.
///
/// The token is a RFC 4122 version-5 (SHA-1, name-based) UUID of the user id
/// in an app-specific namespace, so client and server compute the same value
/// without exchanging it, and the raw user id never reaches the stores.
abstract final class AccountToken {
  /// Default namespace. Apps should pass their own random namespace UUID
  /// (same value on client and server) to prevent cross-app correlation.
  static const defaultNamespace = '8f1c3a52-6a9b-4b8e-9d55-0f7e2b8a4c11';

  static String forUser(String userId, {String namespace = defaultNamespace}) {
    final ns = _uuidBytes(namespace);
    final hash = sha1.convert([...ns, ...utf8.encode(userId)]).bytes;
    final b = hash.sublist(0, 16);
    b[6] = (b[6] & 0x0f) | 0x50; // version 5
    b[8] = (b[8] & 0x3f) | 0x80; // RFC 4122 variant
    final hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static List<int> _uuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32) throw FormatException('Invalid UUID "$uuid"');
    return [
      for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
    ];
  }

  /// Case-insensitive UUID comparison.
  static bool matches(String? a, String? b) =>
      a != null && b != null && a.toLowerCase() == b.toLowerCase();
}
