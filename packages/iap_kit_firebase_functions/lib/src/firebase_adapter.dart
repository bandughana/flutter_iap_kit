import 'dart:async';
import 'dart:typed_data';

import 'package:firebase_admin_sdk/auth.dart';
import 'package:firebase_admin_sdk/firebase_admin_sdk.dart';
import 'package:firebase_functions/firebase_functions.dart';
import 'package:iap_kit_server/iap_kit_server.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;

final _log = Logger('iap_kit.firebase_functions');

/// Creates an [IapAuthenticator] that verifies Firebase Auth ID tokens from
/// `Authorization: Bearer <idToken>` using [adminApp].
///
/// When [allowEmulatorTokens] is true (e.g. `FIREBASE_AUTH_EMULATOR_HOST` is
/// set), [Auth.verifyIdToken] handles emulator tokens via `firebase_admin_sdk`.
IapAuthenticator firebaseAuthAuthenticator(
  FirebaseApp adminApp, {
  bool checkRevoked = false,
  Auth? authOverride,
}) {
  final auth = authOverride ?? adminApp.auth();
  return (IapHttpRequest request) async {
    final header = request.header('authorization');
    if (header == null) return null;
    final match = RegExp(
      r'^Bearer\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    final idToken = match.group(1)!.trim();
    if (idToken.isEmpty) return null;
    try {
      final decoded = await auth.verifyIdToken(
        idToken,
        checkRevoked: checkRevoked,
      );
      return decoded.uid;
    } catch (e) {
      _log.fine('Firebase ID token verification failed: $e');
      return null;
    }
  };
}

/// Converts a Shelf [shelf.Request] (including Cloud Functions `onRequest`
/// triggers) into an [IapHttpRequest] with verbatim raw body bytes and
/// delegates to [handler].
///
/// Set [stripPrefix] if your function is exposed behind a Firebase Hosting
/// rewrite such as `/iap/**` (`stripPrefix: '/iap'`).
Future<shelf.Response> Function(shelf.Request) iapShelfHandler(
  IapHttpHandler handler, {
  String stripPrefix = '',
}) {
  return (shelf.Request request) async {
    final rawBytes = await _collectRawBytes(request);
    final rawPath = request.url.path.startsWith('/')
        ? request.url.path
        : '/${request.url.path}';
    final relativePath = _stripPrefix(rawPath, stripPrefix);

    final iapRequest = IapHttpRequest(
      method: request.method,
      path: relativePath,
      headers: request.headers,
      body: rawBytes,
      query: request.url.queryParameters,
    );
    final iapResponse = await handler.handle(iapRequest);
    return shelf.Response(
      iapResponse.statusCode,
      body: iapResponse.body,
      headers: iapResponse.headers,
    );
  };
}

/// Firebase Callable (`firebase.https.onCall`) handlers backed by [IapService].
///
/// Pass each method into `firebase.https.onCall(name: '...', callables.verify)`
/// inside `runFunctions` (note that `firebase_functions` requires `name` to be
/// a compile-time constant).
///
/// Note: Webhooks (`/webhooks/app-store`, `/webhooks/google-play`,
/// `/webhooks/paystack`) must be served via `firebase.https.onRequest` using
/// [iapShelfHandler], never via callables, because stores do not wrap payloads
/// in Firebase's callable `{"data": ...}` envelope.
class IapFirebaseCallables {
  const IapFirebaseCallables(this.service);

  final IapService service;

  Future<JsonResult> verify(
    CallableRequest<Object?> request,
    CallableResponse<Map<String, dynamic>> response,
  ) => _guarded(() async {
    final uid = _requireUid(request);
    final req = VerifyPurchaseRequest.fromJson(_requireMap(request.data));
    final result = await service.verifyPurchase(uid, req);
    return JsonResult(result.toJson());
  });

  Future<JsonResult> entitlements(
    CallableRequest<Object?> request,
    CallableResponse<Map<String, dynamic>> response,
  ) => _guarded(() async {
    final uid = _requireUid(request);
    final result = await service.entitlements(uid);
    return JsonResult(result.toJson());
  });

  Future<JsonResult> paystackProducts(
    CallableRequest<Object?> request,
    CallableResponse<Map<String, dynamic>> response,
  ) => _guarded(() async {
    final result = await service.paystackProducts();
    return JsonResult(result.toJson());
  });

  Future<JsonResult> paystackCheckout(
    CallableRequest<Object?> request,
    CallableResponse<Map<String, dynamic>> response,
  ) => _guarded(() async {
    final uid = _requireUid(request);
    final req = PaystackCheckoutRequest.fromJson(_requireMap(request.data));
    final result = await service.createPaystackCheckout(uid, req);
    return JsonResult(result.toJson());
  });

  Future<JsonResult> paystackManage(
    CallableRequest<Object?> request,
    CallableResponse<Map<String, dynamic>> response,
  ) => _guarded(() async {
    final uid = _requireUid(request);
    final req = PaystackManageRequest.fromJson(_requireMap(request.data));
    final result = await service.managePaystackSubscription(uid, req);
    return JsonResult(result.toJson());
  });

  static String _requireUid(CallableRequest<Object?> request) {
    final uid = request.auth?.uid;
    if (uid == null || uid.isEmpty) {
      throw HttpResponseException.unauthorized(
        message: 'Please sign in to continue.',
      );
    }
    return uid;
  }

  static Map<String, Object?> _requireMap(Object? data) {
    if (data is! Map) {
      throw HttpResponseException.badRequest(
        message: 'We could not process that request. Please try again.',
      );
    }
    return data.cast<String, Object?>();
  }

  static Future<JsonResult> _guarded(Future<JsonResult> Function() fn) async {
    try {
      return await fn();
    } on HttpResponseException {
      rethrow;
    } on IapApiError catch (e) {
      throw _mapApiError(e);
    } on InsufficientCreditsException {
      throw HttpResponseException(
        400,
        'Insufficient balance for this request.',
        status: 'FAILED_PRECONDITION',
      );
    } on FormatException {
      throw HttpResponseException.badRequest(
        message: 'We could not process that request. Please try again.',
      );
    } on TypeError {
      throw HttpResponseException.badRequest(
        message: 'We could not process that request. Please try again.',
      );
    } catch (e, st) {
      _log.severe('Unhandled callable error', e, st);
      throw HttpResponseException.internalServerError(
        message: 'Something went wrong. Please try again.',
      );
    }
  }

  static HttpResponseException _mapApiError(IapApiError e) {
    final details = [
      {'code': e.code},
    ];
    return switch (e.statusCode) {
      400 => HttpResponseException.badRequest(
        message: e.message,
        details: details,
      ),
      401 => HttpResponseException.unauthorized(
        message: e.message,
        details: details,
      ),
      403 => HttpResponseException.forbidden(
        message: e.message,
        details: details,
      ),
      404 => HttpResponseException.notFound(
        message: e.message,
        details: details,
      ),
      409 => HttpResponseException.conflict(
        message: e.message,
        details: details,
      ),
      503 => HttpResponseException(
        503,
        e.message,
        status: 'UNAVAILABLE',
        details: details,
      ),
      _ => HttpResponseException(
        e.statusCode >= 400 && e.statusCode <= 599 ? e.statusCode : 500,
        e.message,
        details: details,
      ),
    };
  }
}

Future<Uint8List> _collectRawBytes(shelf.Request request) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String _stripPrefix(String path, String prefix) {
  if (prefix.isEmpty || prefix == '/') return path;
  var norm = prefix.startsWith('/') ? prefix : '/$prefix';
  if (norm.endsWith('/')) norm = norm.substring(0, norm.length - 1);
  if (path == norm) return '/';
  if (path.startsWith('$norm/')) return path.substring(norm.length);
  return path;
}
