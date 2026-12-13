import 'package:googleapis_auth/auth_io.dart';
import 'package:http/http.dart' as http;

/// Authentication provider for the Google Play Android Publisher API.
abstract interface class GooglePlayAuth {
  static const androidPublisherScope =
      'https://www.googleapis.com/auth/androidpublisher';

  /// Authenticates using a Google Cloud service account JSON key string.
  factory GooglePlayAuth.serviceAccountJson(
    String serviceAccountJson, {
    http.Client? baseClient,
  }) => _ServiceAccountGooglePlayAuth(
    ServiceAccountCredentials.fromJson(serviceAccountJson),
    baseClient: baseClient,
  );

  /// Authenticates using Application Default Credentials (Cloud Run, GKE,
  /// Cloud Functions for Firebase, or `GOOGLE_APPLICATION_CREDENTIALS`).
  factory GooglePlayAuth.applicationDefault({http.Client? baseClient}) =>
      _AdcGooglePlayAuth(baseClient: baseClient);

  /// Uses a pre-authenticated HTTP client (useful for tests or custom token
  /// management).
  factory GooglePlayAuth.client(http.Client authenticatedClient) =>
      _ClientGooglePlayAuth(authenticatedClient);

  /// Returns a cached or newly created authenticated [http.Client].
  Future<http.Client> client();

  void close();
}

class _ServiceAccountGooglePlayAuth implements GooglePlayAuth {
  _ServiceAccountGooglePlayAuth(this._credentials, {this.baseClient});

  final ServiceAccountCredentials _credentials;
  final http.Client? baseClient;
  Future<AutoRefreshingAuthClient>? _pending;

  @override
  Future<http.Client> client() => _pending ??= clientViaServiceAccount(
    _credentials,
    const [GooglePlayAuth.androidPublisherScope],
    baseClient: baseClient,
  );

  @override
  void close() {
    _pending?.then((c) => c.close());
  }
}

class _AdcGooglePlayAuth implements GooglePlayAuth {
  _AdcGooglePlayAuth({this.baseClient});

  final http.Client? baseClient;
  Future<AutoRefreshingAuthClient>? _pending;

  @override
  Future<http.Client> client() =>
      _pending ??= clientViaApplicationDefaultCredentials(
        scopes: const [GooglePlayAuth.androidPublisherScope],
        baseClient: baseClient,
      );

  @override
  void close() {
    _pending?.then((c) => c.close());
  }
}

class _ClientGooglePlayAuth implements GooglePlayAuth {
  _ClientGooglePlayAuth(this._client);

  final http.Client _client;

  @override
  Future<http.Client> client() async => _client;

  @override
  void close() {}
}
