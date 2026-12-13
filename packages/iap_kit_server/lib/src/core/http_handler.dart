import 'dart:async';
import 'dart:convert';

import 'package:iap_kit_core/iap_kit_core.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import '../repository/iap_repository.dart';
import 'iap_service.dart';
import 'ports.dart';

/// Resolves the authenticated app user id for a request (e.g. verify a
/// Firebase ID token, a Serverpod session, a JWT). Return null when
/// unauthenticated.
typedef IapAuthenticator = FutureOr<String?> Function(IapHttpRequest request);

@immutable
class IapHttpResponse {
  const IapHttpResponse(this.statusCode, this.body, {this.headers = const {}});

  IapHttpResponse.json(int statusCode, Object? json)
    : this(statusCode, jsonEncode(json), headers: const {
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
      });

  final int statusCode;
  final String body;
  final Map<String, String> headers;
}

/// Framework-agnostic router for every iap_kit endpoint ([IapApiPaths]).
///
/// Adapters only convert their native request into an [IapHttpRequest]
/// (with the path relative to the mount point and the *raw* body bytes) and
/// write back the [IapHttpResponse].
class IapHttpHandler {
  IapHttpHandler(this.service, {required this.authenticate});

  final IapService service;
  final IapAuthenticator authenticate;
  static final _log = Logger('iap_kit.http');

  Future<IapHttpResponse> handle(IapHttpRequest request) async {
    try {
      return await _route(request);
    } on IapApiError catch (e) {
      return IapHttpResponse.json(e.statusCode, e.toJson());
    } on InsufficientCreditsException {
      return IapHttpResponse.json(
        409,
        const IapApiError(
          'insufficient_credits',
          'Insufficient balance for this request.',
        ).toJson(),
      );
    } on FormatException {
      return _error(
        400,
        IapErrorCodes.badRequest,
        'We could not process that request. Please try again.',
      );
    } on TypeError {
      return _error(
        400,
        IapErrorCodes.badRequest,
        'We could not process that request. Please try again.',
      );
    } catch (e, st) {
      _log.severe('Unhandled error for ${request.method} ${request.path}', e, st);
      return _error(
        500,
        IapErrorCodes.internal,
        'Something went wrong. Please try again.',
      );
    }
  }

  Future<IapHttpResponse> _route(IapHttpRequest r) async {
    final path = _normalize(r.path);
    final method = r.method.toUpperCase();

    switch ((method, path)) {
      case ('POST', IapApiPaths.verify):
        final user = await _requireUser(r);
        final body = VerifyPurchaseRequest.fromJson(_jsonMap(r));
        final res = await service.verifyPurchase(user, body);
        return IapHttpResponse.json(200, res.toJson());

      case ('GET', IapApiPaths.entitlements):
        final user = await _requireUser(r);
        return IapHttpResponse.json(
          200,
          (await service.entitlements(user)).toJson(),
        );

      case ('GET', IapApiPaths.paystackProducts):
        return IapHttpResponse.json(
          200,
          (await service.paystackProducts()).toJson(),
        );

      case ('POST', IapApiPaths.paystackCheckout):
        final user = await _requireUser(r);
        final body = PaystackCheckoutRequest.fromJson(_jsonMap(r));
        return IapHttpResponse.json(
          200,
          (await service.createPaystackCheckout(user, body)).toJson(),
        );

      case ('POST', IapApiPaths.paystackManage):
        final user = await _requireUser(r);
        final body = PaystackManageRequest.fromJson(_jsonMap(r));
        return IapHttpResponse.json(
          200,
          (await service.managePaystackSubscription(user, body)).toJson(),
        );

      case ('POST', IapApiPaths.appStoreWebhook):
        return _webhook(IapStore.appStore, r);
      case ('POST', IapApiPaths.googlePlayWebhook):
        return _webhook(IapStore.googlePlay, r);
      case ('POST', IapApiPaths.paystackWebhook):
        return _webhook(IapStore.paystack, r);
    }
    return _error(
      404,
      IapErrorCodes.notFound,
      'The requested resource was not found.',
    );
  }

  Future<IapHttpResponse> _webhook(IapStore store, IapHttpRequest r) async {
    final result = await service.handleNotification(store, r);
    return IapHttpResponse.json(result.statusCode, {'result': result.message});
  }

  Future<String> _requireUser(IapHttpRequest r) async {
    final user = await authenticate(r);
    if (user == null || user.isEmpty) {
      throw const IapApiError(
        IapErrorCodes.unauthenticated,
        'Please sign in to continue.',
        statusCode: 401,
      );
    }
    return user;
  }

  static Map<String, Object?> _jsonMap(IapHttpRequest r) {
    final json = r.jsonBody;
    if (json is! Map) throw const FormatException('Expected a JSON object');
    return json.cast<String, Object?>();
  }

  static String _normalize(String p) {
    var path = p.isEmpty ? '/' : p;
    if (!path.startsWith('/')) path = '/$path';
    if (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return path;
  }

  static IapHttpResponse _error(int status, String code, String message) =>
      IapHttpResponse.json(
        status,
        IapApiError(code, message, statusCode: status).toJson(),
      );
}
