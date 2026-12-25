/// App-wide constants. The API base URL lives here and only here -
/// no widget, service, or provider should ever hardcode a URL.
class AppConstants {
  AppConstants._();

  static const String appName = 'GHOSTLINK';

  /// Base URL for the GHOSTLINK backend, matching the OpenAPI
  /// contract's `/api` prefix. Override at build/run time without
  /// editing code, e.g.:
  ///   flutter run --dart-define=GHOSTLINK_API_URL=http://192.168.1.5:8000/api
  /// The default is the public Render deployment, reachable from any
  /// internet-connected phone. For local backend testing, override
  /// with --dart-define=GHOSTLINK_API_URL=http://<pc-lan-ip>:8000/api
  static const String baseUrl = String.fromEnvironment(
    'GHOSTLINK_API_URL',
    defaultValue: 'https://ghostlink-backend-midj.onrender.com/api',
  );
  // Generous timeouts: Render's free tier cold-starts after inactivity
  // and the first request can take ~50s while the instance wakes.
  static const Duration apiConnectTimeout = Duration(seconds: 60);
  static const Duration apiReceiveTimeout = Duration(seconds: 60);
  static const Duration apiSendTimeout = Duration(seconds: 60);

  static const Duration splashDuration = Duration(seconds: 2);
}
