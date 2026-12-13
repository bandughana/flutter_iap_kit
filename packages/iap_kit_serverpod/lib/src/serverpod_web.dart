import 'dart:async';
import 'dart:typed_data';

import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:serverpod/serverpod.dart';

final Expando<Session> _sessionByRequest = Expando<Session>();

/// [IapAuthenticator] that reads the authenticated user identifier from the
/// active Serverpod [Session] attached to incoming [IapKitWebRoute] requests.
///
/// Falls back to [fallback] (for example a `bearerTokenAuthenticator`) when
/// the Serverpod session is not authenticated, or when used outside
/// [IapKitWebRoute].
IapAuthenticator serverpodSessionAuthenticator({IapAuthenticator? fallback}) {
  return (IapHttpRequest request) async {
    final session = _sessionByRequest[request];
    final userId = session?.authenticated?.userIdentifier;
    if (userId != null && userId.isNotEmpty) {
      return userId;
    }
    if (fallback != null) {
      return fallback(request);
    }
    return null;
  };
}

/// Converts a Serverpod/Relic [Request] into an [IapHttpRequest] (preserving
/// raw body bytes verbatim for HMAC webhook verification) and passes it to
/// [handler].
Future<Response> handleServerpodIapRequest(
  Request request,
  IapHttpHandler handler, {
  required String routePath,
  Session? session,
}) async {
  final rawBytes = await _collectRawBytes(request);
  final headers = <String, String>{
    for (final entry in request.headers.toMap().entries)
      entry.key.toLowerCase(): entry.value.join(', '),
  };

  final iapRequest = IapHttpRequest(
    method: request.method.value,
    path: routePath,
    headers: headers,
    body: rawBytes,
    query: request.url.queryParameters,
  );
  if (session != null) {
    _sessionByRequest[iapRequest] = session;
  }
  try {
    final iapResponse = await handler.handle(iapRequest);
    return _toRelicResponse(iapResponse);
  } finally {
    if (session != null) {
      _sessionByRequest[iapRequest] = null;
    }
  }
}

/// Serverpod [Route] forwarding requests to an [IapHttpHandler].
class IapKitWebRoute extends Route {
  /// Creates a route handling [methods] at [path] and routing internally via
  /// [routePath] in [handler].
  IapKitWebRoute(
    this.handler, {
    required super.methods,
    required super.path,
    required this.routePath,
    super.host,
  });

  /// Framework-agnostic HTTP handler processing requests for this route.
  final IapHttpHandler handler;

  /// Canonical `iap_kit` endpoint path (from [IapApiPaths]).
  final String routePath;

  @override
  Future<Result> handleCall(Session session, Request request) {
    return handleServerpodIapRequest(
      request,
      handler,
      routePath: routePath,
      session: session,
    );
  }
}

/// Registers only webhook routes on [webServer] under [prefix] (default `/iap`).
///
/// Recommended when client calls (`verify`, `entitlements`, Paystack checkout)
/// go through [IapEndpointMixin] RPC endpoints while store/PSP notifications
/// arrive over HTTP.
void mountIapKitWebhooks(
  WebServer webServer,
  IapHttpHandler handler, {
  String prefix = '/iap',
  String? host,
}) {
  final mountPath = _mountPrefix(prefix);
  final webhookPaths = [
    IapApiPaths.appStoreWebhook,
    IapApiPaths.googlePlayWebhook,
    IapApiPaths.paystackWebhook,
  ];
  for (final routePath in webhookPaths) {
    webServer.addRoute(
      IapKitWebRoute(
        handler,
        methods: const {Method.post},
        path: routePath,
        routePath: routePath,
        host: host,
      ),
      mountPath,
    );
  }
}

/// Registers every `iap_kit` HTTP endpoint and webhook route on [webServer]
/// under [prefix] (default `/iap`).
void mountIapKitRoutes(
  WebServer webServer,
  IapHttpHandler handler, {
  String prefix = '/iap',
  String? host,
}) {
  final mountPath = _mountPrefix(prefix);
  final endpoints = <({Method method, String path})>[
    (method: Method.post, path: IapApiPaths.verify),
    (method: Method.get, path: IapApiPaths.entitlements),
    (method: Method.get, path: IapApiPaths.paystackProducts),
    (method: Method.post, path: IapApiPaths.paystackCheckout),
    (method: Method.post, path: IapApiPaths.paystackManage),
  ];

  for (final endpoint in endpoints) {
    webServer.addRoute(
      IapKitWebRoute(
        handler,
        methods: {endpoint.method},
        path: endpoint.path,
        routePath: endpoint.path,
        host: host,
      ),
      mountPath,
    );
  }
  mountIapKitWebhooks(webServer, handler, prefix: prefix, host: host);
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

String _mountPrefix(String prefix) {
  var normalized = prefix.trim();
  if (normalized.isEmpty || normalized == '/') return '/';
  if (!normalized.startsWith('/')) normalized = '/$normalized';
  if (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}
