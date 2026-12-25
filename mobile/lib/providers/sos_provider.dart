import 'dart:async';
import 'package:flutter/foundation.dart';

import '../models/enums.dart';
import '../models/sos_request.dart';
import '../services/api_service.dart';
import '../services/mesh_service.dart';
import '../services/outbox_storage.dart';
import '../utils/api_exception.dart';

enum SosLoadState { idle, loading, loaded, error }

enum SosCreationResult { onlineSuccess, offlineQueued, failed }

enum NetworkStatus { online, offline, syncing }

/// State management for ResQMesh AI SOS incidents and Offline Outbox.
/// Automatically handles offline store-and-forward queuing and background sync.
class SosProvider extends ChangeNotifier {
  SosProvider({
    ApiService? apiService,
    OutboxStorage? outboxStorage,
    MeshService? meshService,
  })  : _apiService = apiService ?? ApiService(),
        _outboxStorage = outboxStorage ?? OutboxStorage(),
        _meshService = meshService {
    _initOutbox();
  }

  final ApiService _apiService;
  final OutboxStorage _outboxStorage;
  MeshService? _meshService;

  StreamSubscription? _meshPacketSub;

  void setMeshService(MeshService service) {
    _meshService = service;
    // When a relayed SOS arrives on this phone, refresh so Latest SOS
    // Status shows the sender's details immediately: from the backend
    // if this phone is the gateway, or from the local outbox if it
    // queued the packet for later delivery.
    _meshPacketSub?.cancel();
    _meshPacketSub = service.packetStream.listen((packet) async {
      _lastReceivedSos = packet.payload;
      notifyListeners();
      await refreshOutbox();
      await fetchLatestSos();
    });
  }

  SosLoadState _state = SosLoadState.idle;
  SosRequest? _latestSos;
  SosRequestCreate? _lastReceivedSos;
  SosRequestCreate? get lastReceivedSos => _lastReceivedSos;
  List<SosRequest> _allSos = [];
  List<QueuedSos> _outbox = [];
  String? _errorMessage;

  bool _isSyncing = false;
  // Starts offline until the first health check proves the backend is
  // reachable; the indicator must never claim ONLINE on assumption.
  bool _isOnline = false;
  bool _healthCheckInFlight = false;
  Timer? _autoSyncTimer;
  Timer? _healthTimer;

  SosLoadState get state => _state;
  SosRequest? get latestSos => _latestSos;

  /// Backend incidents merged with SOS held locally on this phone
  /// (queued offline, or received over BLE). The Incident Queue must
  /// show sender details even when this phone cannot reach the
  /// backend; previously it showed only a timeout error.
  List<SosRequest> get allSos {
    final backendIds = _allSos.map((s) => s.clientMessageId).toSet();
    final local = <SosRequest>[];
    for (final queued in _outbox) {
      if (backendIds.contains(queued.localId)) continue;
      local.add(_localIncident(queued.payload, queued.localId, queued.queuedAt));
    }
    final received = _lastReceivedSos;
    if (received != null &&
        !backendIds.contains(received.clientMessageId) &&
        !_outbox.any((q) => q.localId == received.clientMessageId)) {
      local.add(_localIncident(
        received,
        received.clientMessageId ?? 'ble_received',
        DateTime.now().toUtc(),
      ));
    }
    return [...local, ..._allSos];
  }

  SosRequest _localIncident(
    SosRequestCreate payload,
    String localId,
    DateTime createdAt,
  ) {
    final score = switch (payload.emergencyLevel) {
      EmergencyLevel.high => 85.0,
      EmergencyLevel.medium => 55.0,
      EmergencyLevel.low => 25.0,
    };
    return SosRequest(
      uuid: localId,
      victimName: payload.victimName,
      injuryType: payload.injuryType,
      victimCount: payload.victimCount,
      emergencyLevel: payload.emergencyLevel,
      latitude: payload.latitude,
      longitude: payload.longitude,
      batteryPercentage: payload.batteryPercentage,
      deviceId: payload.deviceId,
      clientMessageId: payload.clientMessageId ?? localId,
      priorityScore: score,
      priorityLevel: score >= 70
          ? PriorityLevel.high
          : score >= 40
              ? PriorityLevel.medium
              : PriorityLevel.low,
      status: SosStatus.pending,
      createdAt: createdAt,
      updatedAt: createdAt,
    );
  }
  List<QueuedSos> get outbox => _outbox;
  int get queuedCount => _outbox.length;
  String? get errorMessage => _errorMessage;

  bool get isSyncing => _isSyncing;
  bool get isOnline => _isOnline;

  NetworkStatus get networkStatus {
    if (_isSyncing) return NetworkStatus.syncing;
    // A non-empty outbox does not mean offline; the backend may be
    // reachable with items simply not yet synced.
    if (!_isOnline) return NetworkStatus.offline;
    return NetworkStatus.online;
  }

  Future<void> _initOutbox() async {
    _outbox = await _outboxStorage.loadQueue();
    notifyListeners();

    // Start periodic background auto-sync every 8 seconds. Reload from
    // storage first: MeshService enqueues BLE-received SOS directly, and
    // the in-memory list would otherwise never see them until restart.
    _autoSyncTimer = Timer.periodic(const Duration(seconds: 8), (_) async {
      if (_isSyncing) return;
      await refreshOutbox();
      if (_outbox.isNotEmpty && !_isSyncing) {
        syncOutbox();
      }
    });

    // Poll backend reachability so ONLINE/OFFLINE tracks reality
    // (data toggled, tethering dropped, backend stopped) instead of
    // freezing at whatever the last SOS attempt concluded.
    _checkBackendReachability();
    _healthTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _checkBackendReachability();
    });

    // Try initial sync if outbox already contains items from a previous session
    if (_outbox.isNotEmpty) {
      syncOutbox();
    }
  }

  Future<void> _checkBackendReachability() async {
    if (_healthCheckInFlight) return;
    _healthCheckInFlight = true;
    try {
      final reachable = await _apiService.checkHealth();
      final wasOnline = _isOnline;
      _isOnline = reachable;
      if (reachable != wasOnline) {
        notifyListeners();
      }
      // Connectivity just returned: flush anything queued meanwhile.
      if (reachable && !wasOnline && _outbox.isNotEmpty && !_isSyncing) {
        syncOutbox();
      }
    } finally {
      _healthCheckInFlight = false;
    }
  }

  @override
  void dispose() {
    _autoSyncTimer?.cancel();
    _healthTimer?.cancel();
    _meshPacketSub?.cancel();
    super.dispose();
  }

  /// Fetches all SOS requests from backend and synchronizes with the outbox.
  Future<void> fetchAllSos() async {
    _state = SosLoadState.loading;
    _errorMessage = null;
    notifyListeners();

    try {
      final results = await _apiService.listSos(sort: 'newest');
      _allSos = results;
      _latestSos = results.isNotEmpty ? results.first : null;
      _isOnline = true;
      _state = SosLoadState.loaded;

      // When backend is reachable, trigger outbox synchronization
      if (_outbox.isNotEmpty && !_isSyncing) {
        syncOutbox();
      }
    } on ApiException catch (error) {
      _errorMessage = error.message;
      _isOnline = false;
      _state = SosLoadState.error;
    } catch (_) {
      _isOnline = false;
      _state = SosLoadState.error;
    }

    notifyListeners();
  }

  Future<void> fetchLatestSos() async {
    return fetchAllSos();
  }

  /// Submits an SOS request.
  /// If online: directly posts to FastAPI backend.
  /// If offline / timeout: saves to local Outbox and schedules automatic sync.
  Future<SosCreationResult> createSos(SosRequestCreate payload) async {
    _state = SosLoadState.loading;
    _errorMessage = null;
    notifyListeners();

    // Generate the idempotency key before the first attempt so a retry
    // after a lost response deduplicates on the backend instead of
    // creating a second SOS record.
    final localId =
        'outbox_${DateTime.now().millisecondsSinceEpoch}_${payload.deviceId}';
    final identifiedPayload = payload.copyWith(clientMessageId: localId);

    try {
      // 1. Attempt direct live backend transmission
      await _apiService.createSos(identifiedPayload);
      _isOnline = true;
      // Backend delivery alone does not alert nearby phones: they may
      // have internet yet no route to this backend. Broadcast the SOS
      // packet over BLE too so sender details appear on their devices.
      // Receivers deduplicate by message ID.
      final mesh = _meshService;
      if (mesh != null) {
        unawaited(mesh.broadcastSosToPeers(
          messageId: localId,
          payload: identifiedPayload,
        ));
      }
      await fetchAllSos();
      return SosCreationResult.onlineSuccess;
    } on ApiException catch (error) {
      if (!error.isRetryable) {
        // Permanent rejection (e.g. validation): queueing would retry a
        // payload that can never succeed and block the outbox.
        _errorMessage = error.message;
        _state = SosLoadState.error;
        notifyListeners();
        return SosCreationResult.failed;
      }
      return _queueOffline(localId, identifiedPayload);
    } catch (_) {
      return _queueOffline(localId, identifiedPayload);
    }
  }

  Future<SosCreationResult> _queueOffline(
    String localId,
    SosRequestCreate payload,
  ) async {
    _isOnline = false;
    final queuedItem = QueuedSos(
      localId: localId,
      payload: payload,
      queuedAt: DateTime.now().toUtc(),
    );

    await _outboxStorage.enqueue(queuedItem);
    await refreshOutbox();

    _meshService?.logEvent('SOS', 'Created messageId=$localId');
    _meshService?.logEvent('OUTBOX', 'Queued messageId=$localId');
    _meshService?.updateDiagnostic(DiagnosticStage.sosCreated, true);
    _meshService?.updateDiagnostic(DiagnosticStage.outboxQueued, true);

    _state = SosLoadState.loaded;
    notifyListeners();
    // Immediately try nearby peers; do not wait for a manual relay tap
    // or the next peer-discovery cycle.
    final mesh = _meshService;
    if (mesh != null) {
      unawaited(mesh.autoRelayQueuedToPeers());
    }
    return SosCreationResult.offlineQueued;
  }

  /// Reloads the outbox from persistent storage.
  Future<void> refreshOutbox() async {
    _outbox = await _outboxStorage.loadQueue();
    notifyListeners();
  }

  /// Synchronizes all queued offline SOS requests to the FastAPI backend.
  Future<int> syncOutbox() async {
    if (_isSyncing) return 0;
    // Pick up SOS queued directly by MeshService (BLE gateway path).
    await refreshOutbox();
    if (_outbox.isEmpty) return 0;

    _isSyncing = true;
    notifyListeners();

    int syncedCount = 0;
    final List<QueuedSos> pending = List.from(_outbox);

    for (final item in pending) {
      try {
        // Older queued items may lack an idempotency key; use their
        // localId so retries still deduplicate.
        final payload = item.payload.clientMessageId == null
            ? item.payload.copyWith(clientMessageId: item.localId)
            : item.payload;
        await _apiService.createSos(payload);
        // On verified receipt: remove from local outbox immediately
        await _outboxStorage.remove(item.localId);
        _outbox.removeWhere((q) => q.localId == item.localId);
        syncedCount++;
        _isOnline = true;
      } on ApiException catch (error) {
        if (error.isRetryable) {
          // Backend still unreachable: stop this pass, keep the rest.
          _isOnline = false;
          break;
        }
        // Permanently rejected payload: dead-letter it and continue with
        // later SOS instead of blocking the queue forever.
        await _outboxStorage.moveToDeadLetter(item);
        _outbox.removeWhere((q) => q.localId == item.localId);
        _meshService?.logEvent(
          'OUTBOX',
          'Dead-lettered messageId=${item.localId}: ${error.message}',
        );
      } catch (_) {
        _isOnline = false;
        break;
      }
    }

    if (syncedCount > 0) {
      try {
        final results = await _apiService.listSos(sort: 'newest');
        _allSos = results;
        _latestSos = results.isNotEmpty ? results.first : null;
      } catch (_) {}
    }

    _isSyncing = false;
    notifyListeners();
    return syncedCount;
  }

  /// Updates status of an incident on the backend.
  Future<SosRequest?> updateSosStatus(String uuid, SosStatus newStatus) async {
    try {
      final updated = await _apiService.updateSosStatus(uuid, newStatus);
      final index = _allSos.indexWhere((item) => item.uuid == uuid);
      if (index != -1) {
        _allSos[index] = updated;
      }
      if (_latestSos?.uuid == uuid) {
        _latestSos = updated;
      }
      _isOnline = true;
      notifyListeners();
      return updated;
    } on ApiException catch (error) {
      _errorMessage = error.message;
      notifyListeners();
      return null;
    }
  }
}
