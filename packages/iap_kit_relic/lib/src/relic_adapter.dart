import 'dart:async';
import 'dart:typed_data';

import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:relic/relic.dart';

/// Convenience [IapAuthenticator] extracting a `Bearer <token>` from the
/// `Authorization` header and passing it to [verify].
IapAuthenticator bearerTokenAuthenticator(
  FutureOr<String?> Function(String token) verify,
) {
  return (IapHttpRequest request) {
    final header = request.header('authorization');
    if (header == null) return null;
    final match = RegExp(
      r'^Bearer\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    final token = match.group(1)!.trim();
    if (token.isEmpty) return null;
    return verify(token);
  };
}

/// Converts a Relic [Request] into an [IapHttpRequest] (preserving the raw
/// body bytes verbatim for webhook signature verification) and forwards it to
/// [handler].
Future<Response> handleRelicIapRequest(
  Request request,
  IapHttpHandler handler, {
  String stripPrefix = '',
}) async {
  final rawBytes = await _collectRawBytes(request);
  final relativePath = _stripPrefix(request.url.path, stripPrefix);
  final headers = <String, String>{
    for (final entry in request.headers.toMap().entries)
      entry.key.toLowerCase(): entry.value.join(', '),
  };

  final iapRequest = IapHttpRequest(
    method: request.method.value,
    path: relativePath,
    headers: headers,
    body: rawBytes,
    query: request.url.queryParameters,
  );
  final iapResponse = await handler.handle(iapRequest);
  return _toRelicResponse(iapResponse);
}

/// Returns a Relic [Handler] backed by [handler].
Handler iapKitRelicHandler(
  IapHttpHandler handler, {
  String stripPrefix = '',
}) {
  return (Request request) =>
      handleRelicIapRequest(request, handler, stripPrefix: stripPrefix);
}

/// Convenience extension to mount every `iap_kit` endpoint on a Relic
/// [RelicRouter] or [RelicApp].
extension IapKitRelic on RelicRouter {
  /// Registers all `iap_kit` client and webhook routes under [prefix]
  /// (default `/iap`).
  void mountIapKit(IapHttpHandler handler, {String prefix = '/iap'}) {
    final normalized = _normalizePrefix(prefix);
    final relicHandler = iapKitRelicHandler(handler, stripPrefix: normalized);

    post('$normalized${IapApiPaths.verify}', relicHandler);
    get('$normalized${IapApiPaths.entitlements}', relicHandler);
    get('$normalized${IapApiPaths.paystackProducts}', relicHandler);
    post('$normalized${IapApiPaths.paystackCheckout}', relicHandler);
    post('$normalized${IapApiPaths.paystackManage}', relicHandler);
    post('$normalized${IapApiPaths.appStoreWebhook}', relicHandler);
    post('$normalized${IapApiPaths.googlePlayWebhook}', relicHandler);
    post('$normalized${IapApiPaths.paystackWebhook}', relicHandler);
  }
}

Future<Uint8List> _collectRawBytes(Request request) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Response _toRelicResponse(IapHttpResponse res) {
  final headerMap = <String, List<String>>{};
  for (final entry in res.headers.entries) {
    final key = entry.key.toLowerCase();
    // Content-Type is carried on Relic's Body via mimeType.
    if (key == 'content-type') continue;
    headerMap[entry.key] = [entry.value];
  }
  final isJson = (res.headers['content-type'] ?? '').contains('json');
  return Response(
    res.statusCode,
    headers: Headers.fromMap(headerMap),
    body: Body.fromString(
      res.body,
      mimeType: isJson ? MimeType.json : MimeType.plainText,
    ),
  );
}

String _normalizePrefix(String prefix) {
  if (prefix.isEmpty || prefix == '/') return '';
  var p = prefix.startsWith('/') ? prefix : '/$prefix';
  if (p.endsWith('/')) p = p.substring(0, p.length - 1);
  return p;
}

String _stripPrefix(String path, String prefix) {
  final normalizedPrefix = _normalizePrefix(prefix);
  if (normalizedPrefix.isEmpty) return path;
  if (path == normalizedPrefix) return '/';
  if (path.startsWith('$normalizedPrefix/')) {
    return path.substring(normalizedPrefix.length);
  }
  return path;
}
