package com.example.resqmesh_ai

import android.Manifest
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.os.ParcelUuid
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.UUID

/// Native BLE support for GHOSTLINK:
///
/// 1. Runtime permission requests (Android 12+ Bluetooth permissions are
///    dangerous permissions and must be granted at runtime).
/// 2. A real GATT server. flutter_ble_peripheral only advertises; without
///    a GATT service a connecting peer has nothing to write the SOS
///    packet to, which made the previous relay path incapable of
///    transferring data. Service ff01 exposes:
///      - ff02: writable characteristic carrying the compact SOS packet
///      - ff03: notify characteristic carrying the ACK back to the sender
///    The sender only deletes its outbox copy after receiving that ACK.
class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "ghostlink/ble"
        private const val EVENT_CHANNEL = "ghostlink/ble_events"
        private const val PERMISSION_REQUEST_CODE = 4101
        private val SERVICE_UUID: UUID =
            UUID.fromString("0000ff01-0000-1000-8000-00805f9b34fb")
        private val PACKET_CHAR_UUID: UUID =
            UUID.fromString("0000ff02-0000-1000-8000-00805f9b34fb")
        private val ACK_CHAR_UUID: UUID =
            UUID.fromString("0000ff03-0000-1000-8000-00805f9b34fb")
        private val CCCD_UUID: UUID =
            UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var permissionResult: MethodChannel.Result? = null

    private var advertiser: BluetoothLeAdvertiser? = null
    private var advertiseCallback: AdvertiseCallback? = null
    private var gattServer: BluetoothGattServer? = null
    private var ackCharacteristic: BluetoothGattCharacteristic? = null
    private val connectedDevices = mutableSetOf<BluetoothDevice>()
    private val ackSubscribers = mutableSetOf<BluetoothDevice>()
    private val preparedWrites = mutableMapOf<String, ByteArrayOutputStream>()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPermissions" -> requestBlePermissions(result)
                    "startGattServer" -> result.success(startGattServer())
                    "stopGattServer" -> {
                        stopGattServer()
                        result.success(true)
                    }
                    "startAdvertising" -> startAdvertising(result)
                    "stopAdvertising" -> {
                        stopAdvertising()
                        result.success(true)
                    }
                    "sendAck" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        result.success(bytes != null && sendAck(bytes))
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })
    }

    private fun requiredPermissions(): Array<String> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                // No location permission needed on Android 12+: scan is
                // declared neverForLocation in the manifest. Requiring it
                // disabled all BLE if the user denied location.
            )
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
    }

    private fun hasBlePermissions(): Boolean {
        return requiredPermissions().all {
            ContextCompat.checkSelfPermission(this, it) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestBlePermissions(result: MethodChannel.Result) {
        if (hasBlePermissions()) {
            result.success(true)
            return
        }
        permissionResult = result
        ActivityCompat.requestPermissions(
            this,
            requiredPermissions(),
            PERMISSION_REQUEST_CODE,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PERMISSION_REQUEST_CODE) {
            permissionResult?.success(hasBlePermissions())
            permissionResult = null
        }
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService?) {
            // addService() is async; this is the real success signal.
            mainHandler.post {
                eventSink?.success(
                    mapOf("type" to "service_added", "status" to status),
                )
            }
        }

        override fun onConnectionStateChange(
            device: BluetoothDevice,
            status: Int,
            newState: Int,
        ) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                connectedDevices.add(device)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                connectedDevices.remove(device)
                ackSubscribers.remove(device)
                preparedWrites.remove(device.address)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (characteristic.uuid == PACKET_CHAR_UUID && value != null) {
                if (preparedWrite) {
                    // Long-write: accumulate until onExecuteWrite.
                    val buffer = preparedWrites.getOrPut(device.address) {
                        ByteArrayOutputStream()
                    }
                    buffer.write(value)
                } else {
                    emitPacket(value)
                }
            }
            if (responseNeeded) {
                try {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_SUCCESS,
                        offset,
                        value,
                    )
                } catch (_: SecurityException) {
                }
            }
        }

        override fun onExecuteWrite(
            device: BluetoothDevice,
            requestId: Int,
            execute: Boolean,
        ) {
            val buffer = preparedWrites.remove(device.address)
            if (execute && buffer != null && buffer.size() > 0) {
                emitPacket(buffer.toByteArray())
            }
            try {
                gattServer?.sendResponse(
                    device,
                    requestId,
                    BluetoothGatt.GATT_SUCCESS,
                    0,
                    null,
                )
            } catch (_: SecurityException) {
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (descriptor.uuid == CCCD_UUID) {
                val enabled = value?.contentEquals(
                    BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE,
                ) == true
                if (enabled) ackSubscribers.add(device)
                else ackSubscribers.remove(device)
            }
            if (responseNeeded) {
                try {
                    gattServer?.sendResponse(
                        device,
                        requestId,
                        BluetoothGatt.GATT_SUCCESS,
                        offset,
                        value,
                    )
                } catch (_: SecurityException) {
                }
            }
        }
    }

    private fun emitPacket(bytes: ByteArray) {
        mainHandler.post {
            eventSink?.success(mapOf("type" to "packet", "data" to bytes))
        }
    }

    private fun startGattServer(): Boolean {
        if (gattServer != null) return true
        if (!hasBlePermissions()) return false
        val manager = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
            ?: return false
        val adapter = manager.adapter ?: return false
        if (!adapter.isEnabled) return false

        val packetCharacteristic = BluetoothGattCharacteristic(
            PACKET_CHAR_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        val ackChar = BluetoothGattCharacteristic(
            ACK_CHAR_UUID,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        ackChar.addDescriptor(
            BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or
                    BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        ackCharacteristic = ackChar

        val service = BluetoothGattService(
            SERVICE_UUID,
            BluetoothGattService.SERVICE_TYPE_PRIMARY,
        )
        service.addCharacteristic(packetCharacteristic)
        service.addCharacteristic(ackChar)

        return try {
            val server = manager.openGattServer(this, gattCallback) ?: return false
            val added = server.addService(service)
            if (!added) {
                server.close()
                return false
            }
            gattServer = server
            true
        } catch (_: SecurityException) {
            false
        }
    }

    private fun stopGattServer() {
        try {
            gattServer?.close()
        } catch (_: SecurityException) {
        }
        gattServer = null
        ackCharacteristic = null
        connectedDevices.clear()
        ackSubscribers.clear()
        preparedWrites.clear()
    }

    private fun sendAck(bytes: ByteArray): Boolean {
        val server = gattServer ?: return false
        val characteristic = ackCharacteristic ?: return false
        val targets = ackSubscribers.ifEmpty { connectedDevices }
        if (targets.isEmpty()) return false
        var sent = false
        for (device in targets) {
            try {
                val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    server.notifyCharacteristicChanged(
                        device,
                        characteristic,
                        false,
                        bytes,
                    ) == BluetoothGatt.GATT_SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    characteristic.value = bytes
                    @Suppress("DEPRECATION")
                    server.notifyCharacteristicChanged(device, characteristic, false)
                }
                sent = sent || ok
            } catch (_: SecurityException) {
            }
        }
        return sent
    }

    /// Advertises the GHOSTLINK service UUID in the advertisement and
    /// the phone's Bluetooth device name in the SCAN RESPONSE.
    /// Putting the name in the advertisement itself overflows the
    /// 31-byte legacy limit (128-bit UUID alone takes 18 bytes), which
    /// made Android reject advertising or drop the name, so peers only
    /// saw a generic label. Scan response is a separate 31-byte frame.
    private fun startAdvertising(result: MethodChannel.Result) {
        if (advertiseCallback != null) {
            result.success(true)
            return
        }
        if (!hasBlePermissions()) {
            result.success(false)
            return
        }
        val manager = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        val adapter = manager?.adapter
        val leAdvertiser = adapter?.bluetoothLeAdvertiser
        if (adapter == null || !adapter.isEnabled || leAdvertiser == null) {
            result.success(false)
            return
        }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        val advertiseData = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .build()
        val scanResponse = AdvertiseData.Builder()
            .setIncludeDeviceName(true)
            .build()
        var replied = false
        val callback = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                if (!replied) {
                    replied = true
                    result.success(true)
                }
            }

            override fun onStartFailure(errorCode: Int) {
                advertiseCallback = null
                advertiser = null
                if (!replied) {
                    replied = true
                    result.success(false)
                }
            }
        }
        try {
            advertiser = leAdvertiser
            advertiseCallback = callback
            leAdvertiser.startAdvertising(settings, advertiseData, scanResponse, callback)
        } catch (_: SecurityException) {
            advertiser = null
            advertiseCallback = null
            if (!replied) result.success(false)
        }
    }

    private fun stopAdvertising() {
        try {
            advertiseCallback?.let { advertiser?.stopAdvertising(it) }
        } catch (_: SecurityException) {
        }
        advertiseCallback = null
        advertiser = null
    }

    override fun onDestroy() {
        stopAdvertising()
        stopGattServer()
        super.onDestroy()
    }
}
