import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// Stable per-install device identity.
///
/// The previous implementation returned the Android build ID
/// (`androidInfo.id`), which is shared by every phone on the same OS
/// build, so backend records from different victims collided. This
/// generates a random UUID once and persists it for the install.
class DeviceHelper {
  static const String _deviceIdKey = 'ghostlink_device_id';
  static String? _cached;

  static Future<String> getDeviceId() async {
    if (_cached != null) return _cached!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_deviceIdKey);
    if (id == null || id.isEmpty) {
      id = _newUuid();
      await prefs.setString(_deviceIdKey, id);
    }
    _cached = id;
    return id;
  }

  static String _newUuid() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}
