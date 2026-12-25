import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ble_peer_node.dart';
import '../models/mesh_packet.dart';
import '../models/sos_request.dart';
import '../services/api_service.dart';
import '../services/outbox_storage.dart';

enum DiagnosticStage {
  sosCreated,
  outboxQueued,
  meshPacketCreated,
  gattConnected,
  characteristicFound,
  packetWritten,
  packetReceived,
  backendDelivered,
}

/// GHOSTLINK manual BLE relay transport.
///
/// How a relay actually works now:
/// - Every phone advertises the GHOSTLINK service (ff01) so peers can
///   discover it, and runs a native GATT server (see MainActivity.kt)
///   exposing a writable packet characteristic (ff02) and a notify
///   ACK characteristic (ff03).
/// - The sender connects, subscribes to ACK notifications, writes the
///   compact SOS packet, and waits for the receiver's ACK.
/// - The receiver ACKs only after the SOS is durable: submitted to the
///   backend, or queued in its own outbox.
/// - The sender deletes its outbox copy ONLY on that ACK. Timeout or
///   any failure keeps the SOS queued and reports failure.
///
/// The previous implementation broadcast an oversized advertisement
/// frame, connected to a peer with no GATT service, and deleted the
/// SOS on ACK timeout while reporting success. That silent data-loss
/// path is gone.
class MeshService {
  static const String resqmeshServiceUuid =
      '0000ff01-0000-1000-8000-00805f9b34fb';
  static const String resqmeshCharUuid = '0000ff02-0000-1000-8000-00805f9b34fb';
  static const String resqmeshAckCharUuid =
      '0000ff03-0000-1000-8000-00805f9b34fb';
  static const String _processedIdsKey = 'resqmesh_processed_message_ids';
  static const int _maxProcessedIds = 500;
  static const int _maxReceivedPackets = 100;

  static const MethodChannel _bleChannel = MethodChannel('ghostlink/ble');
  static const EventChannel _bleEvents = EventChannel('ghostlink/ble_events');

  final ApiService _apiService;
  final OutboxStorage _outboxStorage;
  final FlutterBlePeripheral _blePeripheral;

  final Set<String> _processedMessageIds = {};
  final Set<String> _inFlightMessages = {};
  final List<MeshPacket> _receivedPackets = [];
  final Map<String, BlePeerNode> _peerRegistry = {};

  bool _isAdvertising = false;
  bool _isScanning = false;
  bool _transportBusy = false;
  bool _permissionsGranted = false;
  bool _disposed = false;

  int _relayedCount = 0;
  int _deliveredCount = 0;
  int _duplicatesIgnoredCount = 0;

  DateTime? _lastAutoRelayAttempt;
  StreamSubscription? _scanResultsSub;
  StreamSubscription? _bleEventSub;
  StreamSubscription? _adapterStateSub;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;
  Timer? _stalePeerCleanupTimer;

  final StreamController<MeshPacket> _packetStreamController =
      StreamController<MeshPacket>.broadcast();
  final StreamController<String> _logStreamController =
      StreamController<String>.broadcast();
  final StreamController<MapEntry<DiagnosticStage, bool>> _diagnosticController =
      StreamController<MapEntry<DiagnosticStage, bool>>.broadcast();

  MeshService({
    ApiService? apiService,
    OutboxStorage? outboxStorage,
    FlutterBlePeripheral? blePeripheral,
  })  : _apiService = apiService ?? ApiService(),
        _outboxStorage = outboxStorage ?? OutboxStorage(),
        _blePeripheral = blePeripheral ?? FlutterBlePeripheral() {
    initialize();
  }

  bool get isAdvertising => _isAdvertising;
  bool get isScanning => _isScanning;
  bool get isTransferring => _transportBusy;
  bool get permissionsGranted => _permissionsGranted;
  List<MeshPacket> get receivedPackets => List.unmodifiable(_receivedPackets);
  List<BlePeerNode> get peers => List.unmodifiable(_peerRegistry.values);
  List<String> get discoveredNodes =>
      _peerRegistry.values.map((p) => '${p.name} (${p.rssi} dBm)').toList();

  int get relayedCount => _relayedCount;
  int get deliveredCount => _deliveredCount;
  int get duplicatesIgnoredCount => _duplicatesIgnoredCount;

  Stream<MeshPacket> get packetStream => _packetStreamController.stream;
  Stream<String> get logStream => _logStreamController.stream;
  Stream<MapEntry<DiagnosticStage, bool>> get diagnosticStream =>
      _diagnosticController.stream;

  void logEvent(String tag, String message) {
    if (_disposed || _logStreamController.isClosed) return;
    final timestamp = DateTime.now().toIso8601String().substring(11, 19);
    _logStreamController.add('[$timestamp] [GHOSTLINK][$tag] $message');
  }

  void updateDiagnostic(DiagnosticStage stage, bool success) {
    if (_disposed || _diagnosticController.isClosed) return;
    _diagnosticController.add(MapEntry(stage, success));
  }

  Future<void> initialize() async {
    await _loadProcessedMessageIds();

    _stalePeerCleanupTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      _cleanupStalePeers();
    });

    // Android 12+ Bluetooth permissions are runtime permissions; nothing
    // BLE-related may start before they are granted.
    _permissionsGranted = await _requestPermissions();
    if (!_permissionsGranted) {
      logEvent('ERROR', 'Bluetooth permissions not granted; BLE relay disabled');
      return;
    }

    // flutter_blue_plus only learns the real adapter state once its
    // adapterState stream is listened to; without this it stays
    // 'unknown' and scan/connect throw 'Bluetooth must be turned on'
    // even when Bluetooth is actually on.
    _adapterStateSub = FlutterBluePlus.adapterState.listen((state) {
      _adapterState = state;
      logEvent('BLE', 'Adapter state: $state');
      if (state == BluetoothAdapterState.off) {
        _peerRegistry.clear();
        _isScanning = false;
      }
      if (state == BluetoothAdapterState.on && _permissionsGranted) {
        // GATT server start fails if Bluetooth was off/unknown at app
        // launch and was never retried, leaving peers able to connect
        // but finding no GHOSTLINK service. Restart everything on ON.
        _startGattServer().then((ok) {
          logEvent('GATT', 'GATT server running: $ok');
        });
        startAdvertising();
        startBackgroundListenerScan();
      }
    });
    await ensureBluetoothOn();
    _listenForNativePackets();
    final gattStarted = await _startGattServer();
    logEvent('AUTO', gattStarted
        ? 'GATT server running (ff01/ff02/ff03)'
        : 'GATT server failed to start; this phone cannot receive relays');
    await startAdvertising();
    await startBackgroundListenerScan();
  }

  /// BLE relay is impossible with Bluetooth off, and the failure was
  /// silent apart from a console log. Prompt the user to turn it on
  /// (Android system dialog) whenever the app starts or relays.
  Future<bool> ensureBluetoothOn() async {
    try {
      // Wait for the plugin to report the real state; adapterStateNow
      // is 'unknown' until the stream has been listened to, and the
      // plugin throws 'Bluetooth must be turned on' for unknown too.
      var state = _adapterState;
      if (state == BluetoothAdapterState.unknown) {
        state = await FlutterBluePlus.adapterState
            .firstWhere((s) => s != BluetoothAdapterState.unknown)
            .timeout(const Duration(seconds: 5),
                onTimeout: () => BluetoothAdapterState.unknown);
        _adapterState = state;
      }
      if (state == BluetoothAdapterState.on) return true;
      logEvent('BLE', 'Bluetooth state=$state; requesting turn-on');
      await FlutterBluePlus.turnOn();
      state = await FlutterBluePlus.adapterState
          .firstWhere((s) => s == BluetoothAdapterState.on)
          .timeout(const Duration(seconds: 10),
              onTimeout: () => BluetoothAdapterState.off);
      _adapterState = state;
      if (state == BluetoothAdapterState.on) {
        await startAdvertising();
        await startBackgroundListenerScan();
        return true;
      }
      return false;
    } catch (e) {
      logEvent('ERROR', 'Bluetooth turn-on request failed: $e');
      return false;
    }
  }

  Future<bool> _requestPermissions() async {
    try {
      return await _bleChannel.invokeMethod<bool>('requestPermissions') ?? false;
    } on PlatformException catch (e) {
      logEvent('ERROR', 'Permission request failed: ${e.message}');
      return false;
    } on MissingPluginException {
      // Non-Android platform: no native BLE bridge.
      return false;
    }
  }

  Future<bool> _startGattServer() async {
    try {
      return await _bleChannel.invokeMethod<bool>('startGattServer') ?? false;
    } on PlatformException catch (e) {
      logEvent('ERROR', 'GATT server start failed: ${e.message}');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void _listenForNativePackets() {
    _bleEventSub?.cancel();
    _bleEventSub = _bleEvents.receiveBroadcastStream().listen(
      (event) {
        if (event is Map && event['type'] == 'packet') {
          final data = event['data'];
          if (data is Uint8List) {
            processIncomingPacket(data);
          } else if (data is List) {
            processIncomingPacket(data.cast<int>());
          }
        }
      },
      onError: (Object e) => logEvent('ERROR', 'BLE event stream error: $e'),
    );
  }

  Future<void> _loadProcessedMessageIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ids = prefs.getStringList(_processedIdsKey) ?? [];
      _processedMessageIds.addAll(ids);
    } catch (_) {}
  }

  Future<void> _saveProcessedMessageId(String messageId) async {
    _processedMessageIds.add(messageId);
    // Cap growth: keep only the most recent IDs.
    while (_processedMessageIds.length > _maxProcessedIds) {
      _processedMessageIds.remove(_processedMessageIds.first);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_processedIdsKey, _processedMessageIds.toList());
    } catch (_) {}
  }

  bool isDuplicate(String messageId) => _processedMessageIds.contains(messageId);

  /// Advertises the GHOSTLINK service UUID so peers can discover this
  /// phone. The advertisement carries no SOS data: legacy BLE
  /// advertisements cap at 31 bytes and the SOS packet does not fit;
  /// the packet itself travels over the GATT write.
  Future<bool> startAdvertising({Uint8List? initialPayload}) async {
    if (!_permissionsGranted) {
      _permissionsGranted = await _requestPermissions();
      if (!_permissionsGranted) return false;
    }
    try {
      // Native advertising: service UUID in the advertisement, the
      // phone's Bluetooth device name in the scan response. The
      // flutter_ble_peripheral path puts the name in the advertisement
      // itself, which overflows the 31-byte limit next to a 128-bit
      // UUID, so peers never received the device name.
      final started =
          await _bleChannel.invokeMethod<bool>('startAdvertising') ?? false;
      if (started) {
        _isAdvertising = true;
        logEvent('ADV', 'Advertising GHOSTLINK service with device name');
        return true;
      }
      // Fallback for non-Android / native failure: UUID-only advertising
      // still lets peers discover and relay, just without a name.
      final isSupported = await _blePeripheral.isSupported;
      if (!isSupported) {
        logEvent('ERROR', 'BLE peripheral mode not supported on this device');
        return false;
      }
      await _blePeripheral.start(
        advertiseData: AdvertiseData(
          serviceUuid: resqmeshServiceUuid,
          includeDeviceName: false,
        ),
      );
      _isAdvertising = true;
      logEvent('ADV', 'Advertising GHOSTLINK service (no device name)');
      return true;
    } catch (e) {
      logEvent('ERROR', 'Error starting BLE advertisement: $e');
      _isAdvertising = false;
      return false;
    }
  }

  Future<void> stopAdvertising() async {
    try {
      await _bleChannel.invokeMethod<bool>('stopAdvertising');
      await _blePeripheral.stop();
      _isAdvertising = false;
      logEvent('ADV', 'Advertising stopped');
    } catch (e) {
      logEvent('ERROR', 'Error stopping BLE advertisement: $e');
    }
  }

  /// Background scan that keeps the peer registry current.
  Future<void> startBackgroundListenerScan() async {
    if (!_permissionsGranted) return;
    _scanResultsSub?.cancel();
    _scanResultsSub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final canonicalId = BlePeerNode.normalizeId(r.device.remoteId.str);
        final now = DateTime.now();
        // Prefer the phone's real Bluetooth device name; advName carries
        // it from the scan response when platformName is still empty.
        final advertisedName = r.advertisementData.advName;
        final peerName = r.device.platformName.isNotEmpty
            ? r.device.platformName
            : advertisedName;
        final existingPeer = _peerRegistry[canonicalId];
        if (existingPeer != null) {
          existingPeer.rssi = r.rssi;
          existingPeer.lastSeen = now;
          existingPeer.isAvailable = true;
          existingPeer.device = r.device;
          if (peerName.isNotEmpty) {
            existingPeer.name = peerName;
          }
        } else {
          _peerRegistry[canonicalId] = BlePeerNode(
            device: r.device,
            deviceId: canonicalId,
            name: peerName.isNotEmpty
                ? peerName
                : 'GHOSTLINK-Peer (${canonicalId.length > 5 ? canonicalId.substring(canonicalId.length - 5) : canonicalId})',
            rssi: r.rssi,
            lastSeen: now,
          );
        }
      }
      _maybeAutoRelayQueued();
    });

    try {
      // Awaited: an un-awaited startScan turns permission/adapter
      // failures into unhandled async errors.
      await FlutterBluePlus.startScan(
        withServices: [Guid(resqmeshServiceUuid)],
        continuousUpdates: true,
      );
    } catch (e) {
      logEvent('ERROR', 'Background scan failed: $e');
    }
  }

  Future<void> scanForNearbyNodes({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (_isScanning || _transportBusy) {
      logEvent('SCAN', 'Scan skipped: ${_isScanning ? "already scanning" : "transport busy"}');
      return;
    }
    if (!_permissionsGranted) {
      _permissionsGranted = await _requestPermissions();
      if (!_permissionsGranted) {
        logEvent('ERROR', 'Scan aborted: Bluetooth permissions not granted');
        return;
      }
    }

    _isScanning = true;
    logEvent('SCAN', 'Started manual peer scan...');
    try {
      await FlutterBluePlus.startScan(
        withServices: [Guid(resqmeshServiceUuid)],
        timeout: timeout,
      );
      await Future.delayed(timeout);
      await FlutterBluePlus.stopScan();
    } catch (e) {
      logEvent('ERROR', 'Scan error: $e');
    } finally {
      _isScanning = false;
      logEvent('SCAN', 'Stopped');
      // Manual scan stops the shared scanner; restore the background
      // listener it interrupted.
      await startBackgroundListenerScan();
    }
  }

  void _cleanupStalePeers() {
    final now = DateTime.now();
    _peerRegistry.removeWhere((canonicalId, peer) {
      final isStale = now.difference(peer.lastSeen).inSeconds > 45;
      if (isStale) {
        logEvent('PEER', 'Peer expired (stale >45s): $canonicalId (${peer.name})');
      }
      return isStale;
    });
  }

  /// Automatic relay: when a peer is discovered and this phone is
  /// carrying a queued SOS, relay it without waiting for a manual tap.
  /// Throttled so scan-result spam cannot hammer a failing peer.
  void _maybeAutoRelayQueued() {
    if (_transportBusy || _peerRegistry.isEmpty) return;
    final now = DateTime.now();
    if (_lastAutoRelayAttempt != null &&
        now.difference(_lastAutoRelayAttempt!).inSeconds < 20) {
      return;
    }
    _lastAutoRelayAttempt = now;
    autoRelayQueuedToPeers();
  }

  Future<void> autoRelayQueuedToPeers() async {
    if (!await ensureBluetoothOn()) {
      logEvent('AUTO-RELAY', 'Bluetooth OFF; cannot relay');
      return;
    }
    final queued = await _outboxStorage.loadQueue();
    if (queued.isEmpty) return;
    // Relay to every peer that has not ACKed yet; local copies are
    // preserved, so spreading to more peers only helps delivery.
    final first = queued.first;
    final targets = _peerRegistry.values
        .where((p) =>
            p.isAvailable && !first.relayedPeerIds.contains(p.deviceId))
        .toList();
    for (final peer in targets) {
      logEvent('AUTO-RELAY', 'Relaying queued SOS to peer=${peer.name}');
      await relayPendingPacketToPeer(peer);
    }
  }

  /// Relays the oldest queued SOS to [peer] over a GATT write and waits
  /// for the receiver's ACK. Returns true only on a matching ACK; the
  /// outbox copy is deleted only then. Every failure path keeps the SOS.
  Future<bool> relayPendingPacketToPeer(BlePeerNode peer) async {
    if (_transportBusy) {
      logEvent('RELAY', 'ABORT reason=TRANSPORT_BUSY');
      return false;
    }
    if (!_permissionsGranted) {
      _permissionsGranted = await _requestPermissions();
      if (!_permissionsGranted) {
        logEvent('RELAY', 'ABORT reason=PERMISSIONS_NOT_GRANTED');
        return false;
      }
    }

    final queuedItems = await _outboxStorage.loadQueue();
    if (queuedItems.isEmpty) {
      logEvent('RELAY', 'ABORT reason=OUTBOX_EMPTY');
      return false;
    }

    final first = queuedItems.first;
    if (_inFlightMessages.contains(first.localId)) {
      logEvent('RELAY', 'ABORT reason=MESSAGE_ALREADY_IN_FLIGHT (${first.localId})');
      return false;
    }

    final packet = MeshPacket(
      messageId: first.localId,
      originDeviceId: first.payload.deviceId,
      createdAt: first.queuedAt,
      hopCount: first.hopCount,
      maxHops: 5,
      payload: first.payload,
    );
    return _relayPacketToPeer(peer, packet, deleteFromOutboxOnAck: true);
  }

  /// Broadcasts an SOS packet to every discovered GHOSTLINK peer.
  /// Used when the SOS already reached the backend directly: nearby
  /// phones still need the packet over BLE so the sender's details
  /// appear on their devices even if they cannot reach the backend.
  /// Receivers deduplicate by message ID, so this cannot create
  /// duplicate backend records.
  Future<int> broadcastSosToPeers({
    required String messageId,
    required SosRequestCreate payload,
  }) async {
    // Mark our own SOS processed so a peer relaying it back to us is
    // recognised as a duplicate instead of looping.
    await _saveProcessedMessageId(messageId);
    final packet = MeshPacket(
      messageId: messageId,
      originDeviceId: payload.deviceId,
      createdAt: DateTime.now().toUtc(),
      hopCount: 0,
      maxHops: 5,
      payload: payload,
    );
    final targets = _peerRegistry.values.where((p) => p.isAvailable).toList();
    if (targets.isEmpty) {
      logEvent('BROADCAST', 'No GHOSTLINK peers discovered; SOS not broadcast');
      return 0;
    }
    var delivered = 0;
    for (final peer in targets) {
      logEvent('BROADCAST', 'Sending SOS to peer=${peer.name}');
      final ok = await _relayPacketToPeer(
        peer,
        packet,
        deleteFromOutboxOnAck: false,
      );
      if (ok) delivered++;
    }
    logEvent('BROADCAST', 'Delivered to $delivered/${targets.length} peers');
    return delivered;
  }

  /// flutter_blue_plus reports 16-bit UUIDs in short form ('ff01'),
  /// not the full 128-bit string. Comparing against the full UUID
  /// never matched, so relay always reported 'no characteristics'
  /// even though ff01 was right there in the service list.
  bool _uuidMatches(String uuid, String shortCode) {
    final u = uuid.toLowerCase();
    return u == shortCode || u == '0000$shortCode-0000-1000-8000-00805f9b34fb';
  }

  Future<bool> _relayPacketToPeer(
    BlePeerNode peer,
    MeshPacket packet, {
    required bool deleteFromOutboxOnAck,
  }) async {
    // Wait for any in-flight relay instead of aborting: auto-relay and
    // broadcast racing each other used to silently drop one of them.
    var waited = 0;
    while (_transportBusy && waited < 30) {
      await Future.delayed(const Duration(seconds: 1));
      waited++;
    }
    if (_transportBusy) {
      logEvent('RELAY', 'ABORT reason=TRANSPORT_BUSY_TIMEOUT');
      return false;
    }
    _transportBusy = true;
    _inFlightMessages.add(packet.messageId);
    peer.recordAttempt();
    peer.isConnecting = true;
    updateDiagnostic(DiagnosticStage.meshPacketCreated, true);

    final targetDevice = peer.device;
    StreamSubscription<List<int>>? ackSub;
    try {
      if (FlutterBluePlus.isScanningNow) {
        await FlutterBluePlus.stopScan();
        _isScanning = false;
        await Future.delayed(const Duration(milliseconds: 250));
      }

      logEvent('GATT', 'CONNECT_START peer=${peer.name}');
      await targetDevice.connect(
        timeout: const Duration(seconds: 8),
        autoConnect: false,
      );
      logEvent('GATT', 'CONNECT_SUCCESS');
      updateDiagnostic(DiagnosticStage.gattConnected, true);

      try {
        await targetDevice.requestMtu(512);
      } catch (_) {}

      await Future.delayed(const Duration(milliseconds: 600));
      var services = await targetDevice.discoverServices();
      logEvent('GATT',
          'Services: ${services.map((s) => s.uuid.toString()).join(', ')}');
      if (!services.any((s) => _uuidMatches(s.uuid.toString(), 'ff01'))) {
        // Android caches GATT services per device; a peer whose server
        // started after a previous connection can look service-less.
        try {
          await targetDevice.clearGattCache();
        } catch (_) {}
        await Future.delayed(const Duration(seconds: 1));
        services = await targetDevice.discoverServices(); 
        logEvent('GATT',
            'Services retry: ${services.map((s) => s.uuid.toString()).join(', ')}');
      }
      BluetoothCharacteristic? packetChar;
      BluetoothCharacteristic? ackChar;
      for (final service in services) {
        if (!_uuidMatches(service.uuid.toString(), 'ff01')) continue;
        for (final characteristic in service.characteristics) {
          final uuid = characteristic.uuid.toString();
          if (_uuidMatches(uuid, 'ff02')) packetChar = characteristic;
          if (_uuidMatches(uuid, 'ff03')) ackChar = characteristic;
        }
      }

      if (packetChar == null || ackChar == null) {
        // Peer is not running a GHOSTLINK GATT server (old app version or
        // a different device). Keep the SOS; do not fake success.
        logEvent('ERROR', 'Peer has no GHOSTLINK GATT characteristics; SOS retained');
        peer.recordFailure();
        return false;
      }
      updateDiagnostic(DiagnosticStage.characteristicFound, true);

      // Subscribe to ACK notifications before writing, so a fast ACK
      // cannot race past us.
      final ackCompleter = Completer<MeshAck>();
      ackSub = ackChar.lastValueStream.listen((value) {
        if (value.isEmpty || ackCompleter.isCompleted) return;
        try {
          final ack = MeshAck.fromBytes(value);
          if (ack.messageId == packet.messageId) {
            ackCompleter.complete(ack);
          }
        } catch (_) {}
      });
      await ackChar.setNotifyValue(true);

      final compactBytes = packet.toCompactBytes();
      logEvent('TX', 'WRITE messageId=${packet.messageId} bytes=${compactBytes.length}');
      await packetChar.write(compactBytes, withoutResponse: false);
      logEvent('TX', 'WRITE_SUCCESS, waiting for ACK');
      updateDiagnostic(DiagnosticStage.packetWritten, true);

      await ackCompleter.future.timeout(const Duration(seconds: 20));
      logEvent('ACK', 'ACK_RECEIVED messageId=${packet.messageId}');
      if (deleteFromOutboxOnAck) {
        // PRESERVE the local copy: a BLE ACK means a nearby phone has
        // the SOS, not that it reached the backend/rescuers. Deleting
        // here lost SOSes when the receiver stayed offline. The copy
        // is removed only after backend-confirmed sync.
        await _outboxStorage.markRelayed(packet.messageId, peer.deviceId);
        logEvent('OUTBOX',
            'RELAYED to ${peer.name}; local copy preserved until backend delivery');
      } else {
        await _saveProcessedMessageId(packet.messageId);
      }
      _relayedCount++;
      peer.recordSuccess();
      return true;
    } on TimeoutException {
      logEvent('ERROR', 'ACK timeout; SOS retained in outbox');
      peer.recordFailure();
      return false;
    } catch (e) {
      logEvent('ERROR', 'Relay failed, SOS retained: $e');
      updateDiagnostic(DiagnosticStage.packetWritten, false);
      peer.recordFailure();
      return false;
    } finally {
      await ackSub?.cancel();
      try {
        await targetDevice.disconnect();
      } catch (_) {}
      _inFlightMessages.remove(packet.messageId);
      _transportBusy = false;
      peer.isConnecting = false;
      await startBackgroundListenerScan();
    }
  }

  /// Receiver pipeline. Ordering is durability-first: the packet is
  /// marked processed and ACKed only after it is safely stored
  /// (backend submission or local outbox). If storage fails, no ACK is
  /// sent and the sender keeps its copy.
  Future<void> processIncomingPacket(List<int> bytes) async {
    if (MeshAck.isAckPayload(bytes)) {
      // ACKs now arrive as GATT notifications on the sender; a stray ACK
      // frame here needs no action.
      return;
    }

    MeshPacket packet;
    try {
      packet = MeshPacket.fromBytes(bytes);
    } catch (e) {
      logEvent('ERROR', 'Dropped undecodable packet: $e');
      return;
    }
    logEvent('RX', 'PACKET_RECEIVED messageId=${packet.messageId}');

    if (isDuplicate(packet.messageId)) {
      _duplicatesIgnoredCount++;
      logEvent('MESH', 'DUPLICATE_IGNORED messageId=${packet.messageId}');
      await _sendAckResponse(packet.messageId);
      return;
    }

    if (packet.hopCount >= packet.maxHops) {
      logEvent('ERROR', 'DROP_PACKET max hops exceeded ${packet.messageId}');
      return;
    }

    final incremented = packet.incrementHop();
    final gatewayPayload = incremented.payload.copyWith(
      clientMessageId: incremented.messageId,
    );

    // Show sender details on this device immediately; do not wait for
    // the gateway upload, which can hang on a cold backend.
    _receivedPackets.insert(0, incremented);
    if (_receivedPackets.length > _maxReceivedPackets) {
      _receivedPackets.removeRange(_maxReceivedPackets, _receivedPackets.length);
    }
    if (!_packetStreamController.isClosed) {
      _packetStreamController.add(incremented);
    }
    updateDiagnostic(DiagnosticStage.packetReceived, true);

    var durable = false;
    try {
      await _apiService.createSos(gatewayPayload,
          timeout: const Duration(seconds: 6));
      _deliveredCount++;
      durable = true;
      logEvent('GATEWAY', 'API_SUBMIT_SUCCESS messageId=${incremented.messageId}');
      updateDiagnostic(DiagnosticStage.backendDelivered, true);
    } catch (e) {
      logEvent('GATEWAY', 'API_SUBMIT_FAILED, queueing locally: $e');
      try {
        await _outboxStorage.enqueue(
          QueuedSos(
            localId: incremented.messageId,
            payload: gatewayPayload,
            queuedAt: DateTime.now().toUtc(),
            hopCount: incremented.hopCount,
          ),
        );
        durable = true;
        logEvent('OUTBOX', 'Queued on receiver messageId=${incremented.messageId}');
      } catch (storageError) {
        logEvent('ERROR', 'Outbox enqueue failed, not ACKing: $storageError');
      }
    }

    if (!durable) return;

    await _saveProcessedMessageId(packet.messageId);
    await _sendAckResponse(packet.messageId);
    // If we queued it (offline), keep spreading it to other peers;
    // our copy is preserved until backend delivery either way.
    unawaited(autoRelayQueuedToPeers());
  }

  Future<void> _sendAckResponse(String messageId) async {
    final ack = MeshAck(
      messageId: messageId,
      responderDeviceId: 'GATEWAY_NODE',
      ackedAt: DateTime.now().toUtc(),
    );
    try {
      final sent = await _bleChannel.invokeMethod<bool>(
        'sendAck',
        {'bytes': ack.toBytes()},
      );
      logEvent('ACK', sent == true
          ? 'ACK_SENT messageId=$messageId'
          : 'ACK_SEND_FAILED messageId=$messageId (sender will retry)');
    } on PlatformException catch (e) {
      logEvent('ERROR', 'ACK send failed: ${e.message}');
    } on MissingPluginException {
      logEvent('ERROR', 'ACK send unavailable on this platform');
    }
  }

  Future<void> ingestPacket(MeshPacket packet) async {
    await processIncomingPacket(packet.toCompactBytes());
  }

  void dispose() {
    _disposed = true;
    _scanResultsSub?.cancel();
    _bleEventSub?.cancel();
    _stalePeerCleanupTimer?.cancel();
    stopAdvertising();
    _bleChannel.invokeMethod<bool>('stopGattServer').catchError((_) => false);
    _packetStreamController.close();
    _logStreamController.close();
    _diagnosticController.close();
  }
}
