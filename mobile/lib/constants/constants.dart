/// App-wide constants. The API base URL lives here and only here -
/// no widget, service, or provider should ever hardcode a URL.
class AppConstants {
  AppConstants._();

  static const String appName = 'GHOSTLINK';

  /// Base URL for the GHOSTLINK backend, matching the OpenAPI
  /// contract's `/api` prefix. Override at build/run time without
  /// editing code, e.g.:
  ///   flutter run --dart-define=GHOSTLINK_API_URL=http://192.168.1.5:8000/api
  /// The default is the developer PC's LAN address for local testing;
  /// update it when that address changes.
  static const String baseUrl = String.fromEnvironment(
    'GHOSTLINK_API_URL',
    defaultValue: 'http://10.69.205.73:8000/api',
  );
  static const Duration apiConnectTimeout = Duration(seconds: 10);
  static const Duration apiReceiveTimeout = Duration(seconds: 10);
  static const Duration apiSendTimeout = Duration(seconds: 10);

  static const Duration splashDuration = Duration(seconds: 2);
}
