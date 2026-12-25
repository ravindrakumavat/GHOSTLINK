import 'package:dio/dio.dart';

/// A single, human-readable exception type that [ApiService] throws
/// instead of raw [DioException]s. Keeps providers and widgets from
/// ever needing to know about Dio's exception hierarchy.
///
/// [statusCode] and [isRetryable] let the offline outbox distinguish a
/// transient failure (queue and retry) from a permanent rejection
/// (dead-letter instead of blocking the queue forever).
class ApiException implements Exception {
  const ApiException(this.message, {this.statusCode, this.isRetryable = true});

  final String message;
  final int? statusCode;
  final bool isRetryable;

  factory ApiException.fromDioException(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return const ApiException(
          'The connection timed out. Please try again.',
        );
      case DioExceptionType.connectionError:
        return const ApiException(
          'No internet connection. Check your network and try again.',
        );
      case DioExceptionType.badResponse:
        final statusCode = error.response?.statusCode;
        final serverMessage = _extractServerMessage(error.response?.data);
        if (statusCode == 404) {
          return ApiException(
            serverMessage ?? 'The requested SOS request was not found.',
            statusCode: statusCode,
            isRetryable: false,
          );
        }
        if (statusCode != null && statusCode >= 500) {
          return ApiException(
            serverMessage ??
                'The server encountered an error. Please try again later.',
            statusCode: statusCode,
          );
        }
        // 408/429 are transient; other 4xx mean the payload itself was
        // rejected and retrying it unchanged will never succeed.
        final retryable = statusCode == 408 || statusCode == 429;
        return ApiException(
          serverMessage ?? 'The request could not be completed.',
          statusCode: statusCode,
          isRetryable: retryable,
        );
      case DioExceptionType.cancel:
        return const ApiException('The request was cancelled.');
      case DioExceptionType.badCertificate:
        return const ApiException(
          'A secure connection could not be established.',
          isRetryable: false,
        );
      case DioExceptionType.unknown:
        return const ApiException('An unexpected network error occurred.');
    }
  }

  static String? _extractServerMessage(dynamic data) {
    if (data is Map) {
      // Backend contract shape: {"error": "...", "message": "..."}
      if (data['message'] is String) return data['message'] as String;
      // FastAPI default shape: {"detail": "..."} or {"detail": [{...}]}
      final detail = data['detail'];
      if (detail is String) return detail;
      if (detail is List && detail.isNotEmpty) {
        final first = detail.first;
        if (first is Map && first['msg'] is String) {
          return first['msg'] as String;
        }
      }
    }
    return null;
  }

  @override
  String toString() => message;
}
