package io.github.bassmannate.baffle

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Zero-dependency Android BLE GATT bridge exposed over `MethodChannel("baffle/ble")`.
 *
 * Designed for Milestone 7B's F-Droid-compatible M-Vave IR Box read-only BLE
 * hardware probe spike:
 * - Dedicated `HandlerThread("baffle-ble")` for serialized GATT sequencing
 * - Main-thread marshaling for all Flutter replies and callbacks
 * - Hard OTA UUID denylist (`0000ae00`–`0000ae02` logged only if discovered;
 *   never read, written, subscribed to, or exposed)
 * - API 33+ (TIRAMISU) GATT overloads with `< 33` fallbacks and zero new
 *   Kotlin deprecation warnings
 * - One-in-flight chunked writes sized to `max(20, negotiatedMtu - 3)`
 */
class BleBridge(
    private val activity: Activity,
    messenger: BinaryMessenger,
) {
    companion object {
        const val CHANNEL_NAME = "baffle/ble"

        private const val REQ_BLE_PERMISSIONS = 42001

        private const val DEFAULT_SCAN_TIMEOUT_MS = 12_000L
        private const val MIN_SCAN_TIMEOUT_MS = 1_000L
        private const val MAX_SCAN_TIMEOUT_MS = 30_000L

        private const val CONNECT_TIMEOUT_MS = 15_000L
        private const val MTU_TIMEOUT_MS = 2_500L
        private const val WRITE_CHUNK_TIMEOUT_MS = 3_000L

        private const val DEFAULT_MTU = 23
        private const val REQUESTED_MTU = 517
        private const val MIN_ATT_PAYLOAD = 20

        private const val SCAN_DEDUP_INTERVAL_MS = 1_000L
        private const val SCAN_DEDUP_RSSI_DELTA = 4

        private val DATA_SERVICE_UUID: UUID =
            UUID.fromString("0000ae40-0000-1000-8000-00805f9b34fb")
        private val DATA_WRITE_CHAR_UUID: UUID =
            UUID.fromString("0000ae41-0000-1000-8000-00805f9b34fb")
        private val DATA_NOTIFY_CHAR_UUID: UUID =
            UUID.fromString("0000ae42-0000-1000-8000-00805f9b34fb")
        private val CCCD_UUID: UUID =
            UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        private val FORBIDDEN_OTA_SHORT_IDS = setOf("ae00", "ae01", "ae02")
    }

    private data class ScanCacheEntry(
        val name: String,
        val rssi: Int,
        val serviceUuids: List<String>,
        val lastEmittedMs: Long,
    )

    private class PendingConnect(
        val address: String,
        val preferredWriteType: String?,
        val replySuccess: (Map<String, Any>) -> Unit,
        val replyError: (String, String) -> Unit,
        var timeoutRunnable: Runnable? = null,
        var mtuTimeoutRunnable: Runnable? = null,
        val mtuResolved: AtomicBoolean = AtomicBoolean(false),
        var cccdWriteStartMs: Long = 0L,
        var servicesSummary: String = "",
        var otaServicePresent: Boolean = false,
    )

    private class PendingWrite(
        val chunks: List<ByteArray>,
        var nextIndex: Int,
        val writeType: Int,
        val replySuccess: () -> Unit,
        val replyError: (String, String) -> Unit,
        var timeoutRunnable: Runnable? = null,
    )

    private val appContext: Context = activity.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())

    private var handlerThread: HandlerThread? = null
    private var bgHandler: Handler? = null

    private var bluetoothManager: BluetoothManager? = null

    private var pendingPermissionResult: MethodChannel.Result? = null

    private var activeScanner: BluetoothLeScanner? = null
    private var activeScanCallback: ScanCallback? = null
    private var scanTimeoutRunnable: Runnable? = null
    private val scanCache = HashMap<String, ScanCacheEntry>()

    private var activeGatt: BluetoothGatt? = null
    private var activeAddress: String? = null
    private var activeWriteChar: BluetoothGattCharacteristic? = null
    private var activeNotifyChar: BluetoothGattCharacteristic? = null
    private var negotiatedMtu: Int = DEFAULT_MTU
    private var selectedWriteType: Int = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
    private var isConnected: Boolean = false
    private var pendingConnect: PendingConnect? = null
    private var pendingWrite: PendingWrite? = null

    @Volatile
    private var disposed = false

    init {
        if (hasBleFeature()) {
            bluetoothManager =
                appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        }
        channel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        pendingPermissionResult = null
        val handler = bgHandler
        if (handler != null && handlerThread?.isAlive == true) {
            handler.post {
                stopScanInternal(emitLog = false)
                closeGattInternal(emitDisconnect = false, reason = "")
                quitBackgroundThread()
            }
        } else {
            stopScanInternal(emitLog = false)
            closeGattInternal(emitDisconnect = false, reason = "")
            quitBackgroundThread()
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQ_BLE_PERMISSIONS) {
            return false
        }
        val callback = pendingPermissionResult
        pendingPermissionResult = null
        if (callback == null || disposed) {
            return true
        }
        val granted = grantResults.isNotEmpty() &&
            grantResults.all { it == PackageManager.PERMISSION_GRANTED } &&
            hasPermissionsInternal()
        emitDiagnostic("BLE permission request result: granted=$granted (count=${permissions.size})")
        mainHandler.post {
            if (!disposed) {
                callback.success(granted)
            }
        }
        return true
    }

    private fun ensureBgHandler(): Handler {
        val existing = bgHandler
        if (existing != null && handlerThread?.isAlive == true) {
            return existing
        }
        val thread = HandlerThread("baffle-ble")
        thread.start()
        val handler = Handler(thread.looper)
        handlerThread = thread
        bgHandler = handler
        return handler
    }

    private fun quitBackgroundThread() {
        val thread = handlerThread
        handlerThread = null
        bgHandler = null
        thread?.quitSafely()
    }

    private fun hasBleFeature(): Boolean {
        return appContext.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)
    }

    private fun bluetoothAdapter(): BluetoothAdapter? {
        if (!hasBleFeature()) return null
        val manager = bluetoothManager
            ?: (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager).also {
                bluetoothManager = it
            }
        return manager?.adapter
    }

    private fun isSupportedInternal(): Boolean {
        return hasBleFeature() && bluetoothAdapter() != null
    }

    private fun requiredPermissions(): Array<String> {
        return when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.M -> arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
            )
            else -> emptyArray()
        }
    }

    private fun hasPermissionsInternal(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return true
        }
        for (perm in requiredPermissions()) {
            if (activity.checkSelfPermission(perm) != PackageManager.PERMISSION_GRANTED) {
                return false
            }
        }
        return true
    }

    private fun isForbiddenOtaUuid(uuid: String): Boolean {
        val normalized = uuid.trim().lowercase(Locale.ROOT).removePrefix("0x")
        if (FORBIDDEN_OTA_SHORT_IDS.contains(normalized)) {
            return true
        }
        for (shortId in FORBIDDEN_OTA_SHORT_IDS) {
            if (normalized == "0000$shortId" || normalized.startsWith("0000$shortId-")) {
                return true
            }
        }
        return false
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> {
                result.success(isSupportedInternal())
            }
            "hasPermissions" -> {
                result.success(hasPermissionsInternal())
            }
            "requestPermissions" -> {
                handleRequestPermissions(result)
            }
            "isBluetoothEnabled" -> {
                val adapter = bluetoothAdapter()
                result.success(adapter != null && adapter.isEnabled)
            }
            "startScan" -> {
                handleStartScan(call, result)
            }
            "stopScan" -> {
                val handler = ensureBgHandler()
                handler.post {
                    stopScanInternal(emitLog = true)
                    replySuccessMain(result, null)
                }
            }
            "connect" -> {
                handleConnect(call, result)
            }
            "disconnect" -> {
                val handler = ensureBgHandler()
                handler.post {
                    closeGattInternal(emitDisconnect = false, reason = "")
                    replySuccessMain(result, null)
                }
            }
            "sendRawBytes" -> {
                handleSendRawBytes(call, result)
            }
            else -> {
                result.notImplemented()
            }
        }
    }

    private fun handleRequestPermissions(result: MethodChannel.Result) {
        if (!isSupportedInternal()) {
            result.error("notSupported", "Bluetooth LE is not supported on this device.", null)
            return
        }
        if (hasPermissionsInternal()) {
            result.success(true)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            result.error("busy", "A Bluetooth permission request is already in progress.", null)
            return
        }
        val perms = requiredPermissions()
        pendingPermissionResult = result
        emitDiagnostic("Requesting BLE runtime permissions: ${perms.joinToString(", ")}")
        try {
            activity.requestPermissions(perms, REQ_BLE_PERMISSIONS)
        } catch (e: Exception) {
            pendingPermissionResult = null
            result.error("permissionDenied", "Failed to request BLE permissions: ${e.message}", null)
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleStartScan(call: MethodCall, result: MethodChannel.Result) {
        val adapter = bluetoothAdapter()
        if (!isSupportedInternal() || adapter == null) {
            result.error("notSupported", "Bluetooth LE is not supported on this device.", null)
            return
        }
        if (!hasPermissionsInternal()) {
            result.error("permissionDenied", "Bluetooth LE permissions have not been granted.", null)
            return
        }
        if (!adapter.isEnabled) {
            result.error("bluetoothOff", "Bluetooth is turned off. Enable Bluetooth and try again.", null)
            return
        }

        val rawTimeout = call.argument<Number>("timeoutMs")?.toLong() ?: DEFAULT_SCAN_TIMEOUT_MS
        val timeoutMs = rawTimeout.coerceIn(MIN_SCAN_TIMEOUT_MS, MAX_SCAN_TIMEOUT_MS)

        val handler = ensureBgHandler()
        handler.post {
            if (disposed) return@post
            stopScanInternal(emitLog = false)

            val scanner = adapter.bluetoothLeScanner
            if (scanner == null) {
                replyErrorMain(
                    result,
                    "bluetoothOff",
                    "Bluetooth LE scanner is unavailable (ensure Bluetooth is enabled).",
                )
                return@post
            }

            scanCache.clear()
            val callback = object : ScanCallback() {
                override fun onScanResult(callbackType: Int, scanResult: ScanResult) {
                    handler.post {
                        if (!disposed && activeScanCallback === this) {
                            processScanResult(scanResult)
                        }
                    }
                }

                override fun onBatchScanResults(results: MutableList<ScanResult>) {
                    handler.post {
                        if (!disposed && activeScanCallback === this) {
                            for (item in results) {
                                processScanResult(item)
                            }
                        }
                    }
                }

                override fun onScanFailed(errorCode: Int) {
                    handler.post {
                        emitDiagnostic("BLE scan failed with errorCode=$errorCode")
                        if (activeScanCallback === this) {
                            stopScanInternal(emitLog = false)
                        }
                    }
                }
            }

            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                .build()

            try {
                // Intentionally no strict ae40-only ScanFilter so devices omitting ae40
                // from advertisement packets remain visible.
                scanner.startScan(null, settings, callback)
                activeScanner = scanner
                activeScanCallback = callback
                val timeoutTask = Runnable {
                    if (!disposed && activeScanCallback === callback) {
                        emitDiagnostic("BLE scan auto-stopped after ${timeoutMs}ms timeout.")
                        stopScanInternal(emitLog = false)
                    }
                }
                scanTimeoutRunnable = timeoutTask
                handler.postDelayed(timeoutTask, timeoutMs)
                emitDiagnostic("BLE scan started (SCAN_MODE_LOW_LATENCY, timeout=${timeoutMs}ms).")
                replySuccessMain(result, null)
            } catch (e: SecurityException) {
                replyErrorMain(
                    result,
                    "permissionDenied",
                    "Bluetooth scan permission denied: ${e.message ?: "SecurityException"}",
                )
            } catch (e: Exception) {
                replyErrorMain(
                    result,
                    "connectFailed",
                    "Failed to start BLE scan: ${e.message ?: e.toString()}",
                )
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun processScanResult(scanResult: ScanResult) {
        val device = scanResult.device ?: return
        val address = device.address ?: return
        val record = scanResult.scanRecord

        val advName = record?.deviceName?.trim()
        val devName = try {
            device.name?.trim()
        } catch (_: SecurityException) {
            null
        }
        val name = when {
            !advName.isNullOrEmpty() -> advName
            !devName.isNullOrEmpty() -> devName
            else -> ""
        }

        val serviceUuids = record?.serviceUuids
            ?.map { it.uuid.toString().lowercase(Locale.ROOT) }
            ?.distinct()
            ?: emptyList()
        val rssi = scanResult.rssi
        val now = SystemClock.elapsedRealtime()

        val prev = scanCache[address]
        val shouldEmit = prev == null ||
            (name.isNotEmpty() && name != prev.name) ||
            serviceUuids != prev.serviceUuids ||
            kotlin.math.abs(rssi - prev.rssi) >= SCAN_DEDUP_RSSI_DELTA ||
            (now - prev.lastEmittedMs) >= SCAN_DEDUP_INTERVAL_MS

        if (!shouldEmit) {
            return
        }

        val effectiveName = if (name.isNotEmpty()) name else (prev?.name ?: "")
        val effectiveUuids = if (serviceUuids.isNotEmpty()) serviceUuids else (prev?.serviceUuids ?: emptyList())

        scanCache[address] = ScanCacheEntry(
            name = effectiveName,
            rssi = rssi,
            serviceUuids = effectiveUuids,
            lastEmittedMs = now,
        )

        val payload = mapOf(
            "address" to address,
            "name" to effectiveName,
            "rssi" to rssi,
            "serviceUuids" to effectiveUuids,
        )
        mainHandler.post {
            if (!disposed) {
                channel.invokeMethod("onScanResult", payload)
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopScanInternal(emitLog: Boolean) {
        val timeoutTask = scanTimeoutRunnable
        scanTimeoutRunnable = null
        if (timeoutTask != null) {
            bgHandler?.removeCallbacks(timeoutTask)
        }
        val scanner = activeScanner
        val callback = activeScanCallback
        activeScanner = null
        activeScanCallback = null
        if (scanner != null && callback != null) {
            try {
                scanner.stopScan(callback)
                if (emitLog) {
                    emitDiagnostic("BLE scan stopped.")
                }
            } catch (_: Exception) {
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleConnect(call: MethodCall, result: MethodChannel.Result) {
        val adapter = bluetoothAdapter()
        if (!isSupportedInternal() || adapter == null) {
            result.error("notSupported", "Bluetooth LE is not supported on this device.", null)
            return
        }
        if (!hasPermissionsInternal()) {
            result.error("permissionDenied", "Bluetooth LE permissions have not been granted.", null)
            return
        }
        if (!adapter.isEnabled) {
            result.error("bluetoothOff", "Bluetooth is turned off. Enable Bluetooth and try again.", null)
            return
        }

        val address = call.argument<String>("address")?.trim()?.uppercase(Locale.ROOT)
        if (address.isNullOrEmpty() || !BluetoothAdapter.checkBluetoothAddress(address)) {
            result.error("invalidArgs", "connect requires a valid Bluetooth MAC address.", null)
            return
        }

        // Reject any explicit attempt to target forbidden OTA UUIDs if ever supplied.
        val requestedService = call.argument<String>("serviceUuid")
        val requestedWriteChar = call.argument<String>("writeCharUuid")
        val requestedNotifyChar = call.argument<String>("notifyCharUuid")
        for (candidate in listOfNotNull(requestedService, requestedWriteChar, requestedNotifyChar)) {
            if (isForbiddenOtaUuid(candidate)) {
                emitDiagnostic("Blocked forbidden BLE OTA UUID in connect: $candidate")
                result.error("otaBlocked", "Refusing forbidden BLE OTA UUID '$candidate' (ae00-ae02).", null)
                return
            }
        }

        val preferredWriteType = call.argument<String>("preferredWriteType")?.trim()

        val handler = ensureBgHandler()
        handler.post {
            if (disposed) return@post

            if (pendingConnect != null) {
                replyErrorMain(result, "busy", "A BLE connection attempt is already in progress.")
                return@post
            }

            // Always stop scanning and close any previous GATT before opening a new one.
            stopScanInternal(emitLog = false)
            closeGattInternal(emitDisconnect = false, reason = "")

            val completed = AtomicBoolean(false)
            val connectState = PendingConnect(
                address = address,
                preferredWriteType = preferredWriteType,
                replySuccess = { metadata ->
                    if (completed.compareAndSet(false, true)) {
                        replySuccessMain(result, metadata)
                    }
                },
                replyError = { code, message ->
                    if (completed.compareAndSet(false, true)) {
                        replyErrorMain(result, code, message)
                    }
                },
            )
            pendingConnect = connectState
            activeAddress = address
            negotiatedMtu = DEFAULT_MTU
            selectedWriteType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT

            val timeoutTask = Runnable {
                if (pendingConnect === connectState) {
                    emitDiagnostic("BLE connect timed out after ${CONNECT_TIMEOUT_MS}ms for $address.")
                    failPendingConnect("timeout", "BLE connection to $address timed out.")
                }
            }
            connectState.timeoutRunnable = timeoutTask
            handler.postDelayed(timeoutTask, CONNECT_TIMEOUT_MS)

            try {
                val device = adapter.getRemoteDevice(address)
                emitDiagnostic("Opening BLE GATT (TRANSPORT_LE) to $address...")
                val gatt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    device.connectGatt(appContext, false, createGattCallback(handler), BluetoothDevice.TRANSPORT_LE)
                } else {
                    device.connectGatt(appContext, false, createGattCallback(handler))
                }
                if (gatt == null) {
                    failPendingConnect("connectFailed", "connectGatt returned null for $address.")
                    return@post
                }
                activeGatt = gatt
            } catch (e: SecurityException) {
                failPendingConnect("permissionDenied", "BLE connect permission denied: ${e.message}")
            } catch (e: Exception) {
                failPendingConnect("connectFailed", "BLE connect failed: ${e.message ?: e.toString()}")
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun createGattCallback(handler: Handler): BluetoothGattCallback {
        return object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                handler.post {
                    handleConnectionStateChange(gatt, status, newState, handler)
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                handler.post {
                    handleMtuChanged(gatt, mtu, status)
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                handler.post {
                    handleServicesDiscovered(gatt, status)
                }
            }

            override fun onDescriptorWrite(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int,
            ) {
                handler.post {
                    handleDescriptorWrite(gatt, descriptor, status)
                }
            }

            override fun onCharacteristicWrite(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                handler.post {
                    handleCharacteristicWrite(gatt, characteristic, status, handler)
                }
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
            ) {
                val copy = value.copyOf()
                val charUuid = characteristic.uuid
                handler.post {
                    handleCharacteristicChanged(gatt, charUuid, copy)
                }
            }

            @Suppress("DEPRECATION")
            @Deprecated("Deprecated in API 33")
            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
            ) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    val copy = characteristic.value?.copyOf() ?: return
                    val charUuid = characteristic.uuid
                    handler.post {
                        handleCharacteristicChanged(gatt, charUuid, copy)
                    }
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleConnectionStateChange(
        gatt: BluetoothGatt,
        status: Int,
        newState: Int,
        handler: Handler,
    ) {
        if (disposed || gatt !== activeGatt) {
            safeCloseGatt(gatt)
            return
        }

        emitDiagnostic("onConnectionStateChange: status=$status, newState=$newState")

        if (status != BluetoothGatt.GATT_SUCCESS) {
            val detail = "GATT error status=$status (state=$newState)."
            if (pendingConnect != null) {
                failPendingConnect("connectFailed", "BLE connection failed: $detail")
            } else {
                closeGattInternal(emitDisconnect = true, reason = "BLE disconnected: $detail")
            }
            return
        }

        when (newState) {
            BluetoothProfile.STATE_CONNECTED -> {
                val conn = pendingConnect ?: return
                emitDiagnostic("GATT connected; requesting MTU $REQUESTED_MTU...")
                val mtuFallback = Runnable {
                    if (pendingConnect === conn && conn.mtuResolved.compareAndSet(false, true)) {
                        negotiatedMtu = DEFAULT_MTU
                        val payload = effectivePayloadSize()
                        emitDiagnostic(
                            "onMtuChanged timed out after ${MTU_TIMEOUT_MS}ms; " +
                                "falling back to MTU=$negotiatedMtu (payload=${payload}B). " +
                                "Starting discoverServices()...",
                        )
                        startServiceDiscovery(gatt)
                    }
                }
                conn.mtuTimeoutRunnable = mtuFallback
                handler.postDelayed(mtuFallback, MTU_TIMEOUT_MS)

                val requested = try {
                    gatt.requestMtu(REQUESTED_MTU)
                } catch (e: Exception) {
                    emitDiagnostic("requestMtu threw ${e.message}; falling back to MTU $DEFAULT_MTU.")
                    false
                }
                if (!requested && conn.mtuResolved.compareAndSet(false, true)) {
                    handler.removeCallbacks(mtuFallback)
                    conn.mtuTimeoutRunnable = null
                    negotiatedMtu = DEFAULT_MTU
                    emitDiagnostic(
                        "requestMtu returned false; using default MTU=$negotiatedMtu " +
                            "(payload=${effectivePayloadSize()}B). Starting discoverServices()...",
                    )
                    startServiceDiscovery(gatt)
                }
            }
            BluetoothProfile.STATE_DISCONNECTED -> {
                if (pendingConnect != null) {
                    failPendingConnect("connectFailed", "BLE peripheral disconnected during setup (status=$status).")
                } else {
                    closeGattInternal(
                        emitDisconnect = true,
                        reason = "BLE peripheral disconnected (status=$status).",
                    )
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
        if (disposed || gatt !== activeGatt) return
        val conn = pendingConnect
        if (conn == null) {
            // Post-connect unsolicited MTU change; update payload ceiling safely.
            if (status == BluetoothGatt.GATT_SUCCESS && mtu >= DEFAULT_MTU) {
                negotiatedMtu = mtu
                emitDiagnostic(
                    "Post-connect MTU update: mtu=$negotiatedMtu, effectivePayload=${effectivePayloadSize()}B.",
                )
            }
            return
        }

        if (!conn.mtuResolved.compareAndSet(false, true)) {
            return
        }
        conn.mtuTimeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
        conn.mtuTimeoutRunnable = null

        negotiatedMtu = if (status == BluetoothGatt.GATT_SUCCESS && mtu >= DEFAULT_MTU) {
            mtu
        } else {
            DEFAULT_MTU
        }
        emitDiagnostic(
            "MTU negotiated: mtu=$negotiatedMtu (status=$status), " +
                "effectivePayload=${effectivePayloadSize()}B. Discovering services...",
        )
        startServiceDiscovery(gatt)
    }

    @SuppressLint("MissingPermission")
    private fun startServiceDiscovery(gatt: BluetoothGatt) {
        try {
            if (!gatt.discoverServices()) {
                failPendingConnect("connectFailed", "BluetoothGatt.discoverServices() returned false.")
            }
        } catch (e: SecurityException) {
            failPendingConnect("permissionDenied", "discoverServices permission denied: ${e.message}")
        } catch (e: Exception) {
            failPendingConnect("connectFailed", "discoverServices failed: ${e.message ?: e.toString()}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleServicesDiscovered(gatt: BluetoothGatt, status: Int) {
        if (disposed || gatt !== activeGatt) return
        val conn = pendingConnect ?: return

        if (status != BluetoothGatt.GATT_SUCCESS) {
            failPendingConnect("connectFailed", "Service discovery failed (status=$status).")
            return
        }

        val summaryBuilder = StringBuilder()
        var otaPresent = false
        for (service in gatt.services) {
            val svcUuidStr = service.uuid.toString().lowercase(Locale.ROOT)
            val svcIsOta = isForbiddenOtaUuid(svcUuidStr)
            if (svcIsOta) {
                otaPresent = true
            }
            if (summaryBuilder.isNotEmpty()) {
                summaryBuilder.append("; ")
            }
            summaryBuilder.append(shortUuidLabel(svcUuidStr))
            if (svcIsOta) {
                summaryBuilder.append("[OTA-BLOCKED]")
            }
            val chars = service.characteristics
            if (chars.isNotEmpty()) {
                summaryBuilder.append("(")
                summaryBuilder.append(
                    chars.joinToString(",") { ch ->
                        val chUuid = ch.uuid.toString().lowercase(Locale.ROOT)
                        if (isForbiddenOtaUuid(chUuid)) {
                            otaPresent = true
                            "${shortUuidLabel(chUuid)}[OTA-BLOCKED]"
                        } else {
                            "${shortUuidLabel(chUuid)}:${formatCharProperties(ch.properties)}"
                        }
                    },
                )
                summaryBuilder.append(")")
            }
        }
        conn.servicesSummary = summaryBuilder.toString()
        conn.otaServicePresent = otaPresent

        emitDiagnostic("Services discovered: ${conn.servicesSummary}")
        if (otaPresent) {
            emitDiagnostic(
                "OTA service/characteristic (ae00-ae02) present on peripheral; " +
                    "logged only and strictly blocked from read/write/notify.",
            )
        }

        // Hard safety check: verify target UUIDs are never OTA UUIDs.
        if (isForbiddenOtaUuid(DATA_SERVICE_UUID.toString()) ||
            isForbiddenOtaUuid(DATA_WRITE_CHAR_UUID.toString()) ||
            isForbiddenOtaUuid(DATA_NOTIFY_CHAR_UUID.toString())
        ) {
            failPendingConnect("otaBlocked", "Refusing forbidden OTA UUID.")
            return
        }

        val dataService = gatt.getService(DATA_SERVICE_UUID)
        if (dataService == null) {
            failPendingConnect(
                "serviceNotFound",
                "M-Vave BLE data service 0000ae40 was not found on ${conn.address}.",
            )
            return
        }

        val writeChar = dataService.getCharacteristic(DATA_WRITE_CHAR_UUID)
        if (writeChar == null) {
            failPendingConnect(
                "charNotFound",
                "M-Vave BLE write characteristic 0000ae41 was not found.",
            )
            return
        }

        val notifyChar = dataService.getCharacteristic(DATA_NOTIFY_CHAR_UUID)
        if (notifyChar == null) {
            failPendingConnect(
                "charNotFound",
                "M-Vave BLE notify characteristic 0000ae42 was not found.",
            )
            return
        }

        val writeProps = writeChar.properties
        val notifyProps = notifyChar.properties
        val supportsDefault = (writeProps and BluetoothGattCharacteristic.PROPERTY_WRITE) != 0
        val supportsNoResponse =
            (writeProps and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0

        selectedWriteType = when {
            conn.preferredWriteType.equals("noResponse", ignoreCase = true) && supportsNoResponse ->
                BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            conn.preferredWriteType.equals("default", ignoreCase = true) && supportsDefault ->
                BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            supportsDefault -> BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            supportsNoResponse -> BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            else -> BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        }

        emitDiagnostic(
            "Bound ae41 props=0x${writeProps.toString(16)} (${formatCharProperties(writeProps)}), " +
                "selectedWriteType=${writeTypeLabel(selectedWriteType)}; " +
                "ae42 props=0x${notifyProps.toString(16)} (${formatCharProperties(notifyProps)}).",
        )

        val notifyEnabled = try {
            gatt.setCharacteristicNotification(notifyChar, true)
        } catch (e: Exception) {
            failPendingConnect("writeFailed", "setCharacteristicNotification(ae42) failed: ${e.message}")
            return
        }
        if (!notifyEnabled) {
            failPendingConnect("writeFailed", "setCharacteristicNotification(ae42, true) returned false.")
            return
        }

        val cccd = notifyChar.getDescriptor(CCCD_UUID)
        if (cccd == null) {
            failPendingConnect(
                "charNotFound",
                "CCCD descriptor 00002902 was not found on notify characteristic 0000ae42.",
            )
            return
        }

        activeWriteChar = writeChar
        activeNotifyChar = notifyChar
        conn.cccdWriteStartMs = SystemClock.elapsedRealtime()

        val cccdStarted = writeDescriptorCompat(
            gatt,
            cccd,
            BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE,
        )
        if (!cccdStarted) {
            failPendingConnect("writeFailed", "Failed to initiate CCCD notification write on ae42.")
            return
        }
        emitDiagnostic("Writing CCCD ENABLE_NOTIFICATION_VALUE on ae42...")
    }

    private fun handleDescriptorWrite(
        gatt: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
        status: Int,
    ) {
        if (disposed || gatt !== activeGatt) return
        val conn = pendingConnect ?: return
        if (descriptor.uuid != CCCD_UUID) return

        val cccdElapsedMs = (SystemClock.elapsedRealtime() - conn.cccdWriteStartMs).coerceAtLeast(0L)
        if (status != BluetoothGatt.GATT_SUCCESS) {
            failPendingConnect(
                "writeFailed",
                "CCCD descriptor write failed (status=$status, elapsed=${cccdElapsedMs}ms).",
            )
            return
        }

        conn.timeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
        conn.timeoutRunnable = null
        conn.mtuTimeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
        conn.mtuTimeoutRunnable = null
        pendingConnect = null
        isConnected = true

        val writeProps = activeWriteChar?.properties ?: 0
        val notifyProps = activeNotifyChar?.properties ?: 0
        val payloadSize = effectivePayloadSize()

        emitDiagnostic(
            "CCCD enabled in ${cccdElapsedMs}ms. Connection ready " +
                "(MTU=$negotiatedMtu, payload=${payloadSize}B, writeType=${writeTypeLabel(selectedWriteType)}).",
        )

        val metadata = mapOf<String, Any>(
            "address" to conn.address,
            "mtu" to negotiatedMtu,
            "payloadSize" to payloadSize,
            "writeCharProperties" to writeProps,
            "writeCharPropertiesText" to formatCharProperties(writeProps),
            "selectedWriteType" to writeTypeLabel(selectedWriteType),
            "notifyCharProperties" to notifyProps,
            "notifyCharPropertiesText" to formatCharProperties(notifyProps),
            "servicesSummary" to conn.servicesSummary,
            "otaServicePresent" to conn.otaServicePresent,
            "cccdWriteTimeMs" to cccdElapsedMs,
            "androidSdkInt" to Build.VERSION.SDK_INT,
            "deviceModel" to "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
        )
        conn.replySuccess(metadata)
    }

    @SuppressLint("MissingPermission")
    private fun handleSendRawBytes(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        if (bytes == null || bytes.isEmpty()) {
            result.error("invalidArgs", "sendRawBytes requires non-empty ByteArray argument 'bytes'.", null)
            return
        }
        val overrideWriteType = call.argument<String>("writeType")?.trim()

        val handler = ensureBgHandler()
        handler.post {
            if (disposed) return@post

            val gatt = activeGatt
            val writeChar = activeWriteChar
            if (!isConnected || gatt == null || writeChar == null) {
                replyErrorMain(result, "notConnected", "BLE peripheral is not connected.")
                return@post
            }

            if (isForbiddenOtaUuid(writeChar.uuid.toString())) {
                replyErrorMain(result, "otaBlocked", "Refusing write to forbidden OTA characteristic.")
                return@post
            }

            if (pendingWrite != null) {
                replyErrorMain(result, "busy", "Another BLE write sequence is already in flight.")
                return@post
            }

            val writeType = when {
                overrideWriteType.equals("noResponse", ignoreCase = true) ->
                    BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                overrideWriteType.equals("default", ignoreCase = true) ->
                    BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                else -> selectedWriteType
            }

            val chunkSize = effectivePayloadSize()
            val chunks = ArrayList<ByteArray>((bytes.size + chunkSize - 1) / chunkSize)
            var offset = 0
            while (offset < bytes.size) {
                val end = minOf(offset + chunkSize, bytes.size)
                chunks.add(bytes.copyOfRange(offset, end))
                offset = end
            }

            val completed = AtomicBoolean(false)
            val state = PendingWrite(
                chunks = chunks,
                nextIndex = 0,
                writeType = writeType,
                replySuccess = {
                    if (completed.compareAndSet(false, true)) {
                        replySuccessMain(result, null)
                    }
                },
                replyError = { code, message ->
                    if (completed.compareAndSet(false, true)) {
                        replyErrorMain(result, code, message)
                    }
                },
            )
            pendingWrite = state
            sendNextWriteChunk(gatt, writeChar, state, handler)
        }
    }

    @SuppressLint("MissingPermission")
    private fun sendNextWriteChunk(
        gatt: BluetoothGatt,
        writeChar: BluetoothGattCharacteristic,
        state: PendingWrite,
        handler: Handler,
    ) {
        if (state.nextIndex >= state.chunks.size) {
            pendingWrite = null
            state.replySuccess()
            return
        }

        val chunk = state.chunks[state.nextIndex]
        val timeoutTask = Runnable {
            if (pendingWrite === state) {
                pendingWrite = null
                emitDiagnostic(
                    "BLE write chunk ${state.nextIndex + 1}/${state.chunks.size} " +
                        "timed out after ${WRITE_CHUNK_TIMEOUT_MS}ms.",
                )
                state.replyError(
                    "timeout",
                    "BLE characteristic write timed out on chunk ${state.nextIndex + 1}/${state.chunks.size}.",
                )
            }
        }
        state.timeoutRunnable = timeoutTask
        handler.postDelayed(timeoutTask, WRITE_CHUNK_TIMEOUT_MS)

        val ok = try {
            writeCharacteristicCompat(gatt, writeChar, chunk, state.writeType)
        } catch (e: SecurityException) {
            handler.removeCallbacks(timeoutTask)
            state.timeoutRunnable = null
            pendingWrite = null
            state.replyError("permissionDenied", "BLE write permission denied: ${e.message}")
            return
        } catch (e: Exception) {
            handler.removeCallbacks(timeoutTask)
            state.timeoutRunnable = null
            pendingWrite = null
            state.replyError("writeFailed", "BLE write threw exception: ${e.message ?: e.toString()}")
            return
        }

        if (!ok) {
            handler.removeCallbacks(timeoutTask)
            state.timeoutRunnable = null
            pendingWrite = null
            state.replyError(
                "writeFailed",
                "BLE writeCharacteristic rejected chunk ${state.nextIndex + 1}/${state.chunks.size}.",
            )
        }
    }

    private fun handleCharacteristicWrite(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        status: Int,
        handler: Handler,
    ) {
        if (disposed || gatt !== activeGatt) return
        val state = pendingWrite ?: return
        if (characteristic.uuid != DATA_WRITE_CHAR_UUID) return

        state.timeoutRunnable?.let { handler.removeCallbacks(it) }
        state.timeoutRunnable = null

        if (status != BluetoothGatt.GATT_SUCCESS) {
            pendingWrite = null
            emitDiagnostic(
                "onCharacteristicWrite failed on chunk ${state.nextIndex + 1}/${state.chunks.size}: status=$status",
            )
            state.replyError(
                "writeFailed",
                "BLE characteristic write failed with GATT status $status.",
            )
            return
        }

        state.nextIndex += 1
        if (state.nextIndex >= state.chunks.size) {
            pendingWrite = null
            state.replySuccess()
        } else {
            val writeChar = activeWriteChar
            if (writeChar == null) {
                pendingWrite = null
                state.replyError("notConnected", "BLE write characteristic lost mid-transfer.")
                return
            }
            sendNextWriteChunk(gatt, writeChar, state, handler)
        }
    }

    private fun handleCharacteristicChanged(
        gatt: BluetoothGatt,
        characteristicUuid: UUID,
        value: ByteArray,
    ) {
        if (disposed || gatt !== activeGatt) return
        if (isForbiddenOtaUuid(characteristicUuid.toString())) {
            emitDiagnostic("Ignored unexpected notification from forbidden OTA UUID $characteristicUuid.")
            return
        }
        if (characteristicUuid != DATA_NOTIFY_CHAR_UUID) {
            return
        }
        if (value.isEmpty()) return
        mainHandler.post {
            if (!disposed) {
                channel.invokeMethod("onRawBytes", value)
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun writeCharacteristicCompat(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
        writeType: Int,
    ): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            gatt.writeCharacteristic(characteristic, value, writeType) ==
                BluetoothStatusCodes.SUCCESS
        } else {
            writeCharacteristicLegacy(gatt, characteristic, value, writeType)
        }
    }

    @Suppress("DEPRECATION")
    @SuppressLint("MissingPermission")
    private fun writeCharacteristicLegacy(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
        writeType: Int,
    ): Boolean {
        characteristic.writeType = writeType
        characteristic.value = value
        return gatt.writeCharacteristic(characteristic)
    }

    @SuppressLint("MissingPermission")
    private fun writeDescriptorCompat(
        gatt: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
        value: ByteArray,
    ): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            gatt.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
        } else {
            writeDescriptorLegacy(gatt, descriptor, value)
        }
    }

    @Suppress("DEPRECATION")
    @SuppressLint("MissingPermission")
    private fun writeDescriptorLegacy(
        gatt: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
        value: ByteArray,
    ): Boolean {
        descriptor.value = value
        return gatt.writeDescriptor(descriptor)
    }

    private fun failPendingConnect(code: String, message: String) {
        val conn = pendingConnect
        pendingConnect = null
        if (conn != null) {
            conn.timeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
            conn.timeoutRunnable = null
            conn.mtuTimeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
            conn.mtuTimeoutRunnable = null
        }
        closeGattInternal(emitDisconnect = false, reason = "")
        conn?.replyError?.invoke(code, message)
    }

    @SuppressLint("MissingPermission")
    private fun closeGattInternal(emitDisconnect: Boolean, reason: String) {
        val conn = pendingConnect
        pendingConnect = null
        if (conn != null) {
            conn.timeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
            conn.timeoutRunnable = null
            conn.mtuTimeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
            conn.mtuTimeoutRunnable = null
            conn.replyError("connectFailed", reason.ifEmpty { "BLE connection cancelled." })
        }

        val writeState = pendingWrite
        pendingWrite = null
        if (writeState != null) {
            writeState.timeoutRunnable?.let { bgHandler?.removeCallbacks(it) }
            writeState.timeoutRunnable = null
            writeState.replyError("notConnected", reason.ifEmpty { "BLE disconnected." })
        }

        val gatt = activeGatt
        val wasConnected = isConnected
        activeGatt = null
        activeAddress = null
        activeWriteChar = null
        activeNotifyChar = null
        isConnected = false
        negotiatedMtu = DEFAULT_MTU

        if (gatt != null) {
            try {
                gatt.disconnect()
            } catch (_: Exception) {
            }
            safeCloseGatt(gatt)
        }

        if (emitDisconnect && wasConnected && !disposed) {
            mainHandler.post {
                if (!disposed) {
                    channel.invokeMethod(
                        "onDisconnected",
                        reason.ifEmpty { "BLE peripheral disconnected." },
                    )
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun safeCloseGatt(gatt: BluetoothGatt) {
        try {
            gatt.close()
        } catch (_: Exception) {
        }
    }

    private fun effectivePayloadSize(): Int = maxOf(MIN_ATT_PAYLOAD, negotiatedMtu - 3)

    private fun formatCharProperties(props: Int): String {
        val flags = mutableListOf<String>()
        if ((props and BluetoothGattCharacteristic.PROPERTY_READ) != 0) flags.add("READ")
        if ((props and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0) flags.add("WRITE_NO_RESP")
        if ((props and BluetoothGattCharacteristic.PROPERTY_WRITE) != 0) flags.add("WRITE")
        if ((props and BluetoothGattCharacteristic.PROPERTY_NOTIFY) != 0) flags.add("NOTIFY")
        if ((props and BluetoothGattCharacteristic.PROPERTY_INDICATE) != 0) flags.add("INDICATE")
        return if (flags.isEmpty()) "NONE(0x${props.toString(16)})" else flags.joinToString("|")
    }

    private fun writeTypeLabel(writeType: Int): String {
        return when (writeType) {
            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE -> "WRITE_TYPE_NO_RESPONSE"
            BluetoothGattCharacteristic.WRITE_TYPE_SIGNED -> "WRITE_TYPE_SIGNED"
            else -> "WRITE_TYPE_DEFAULT"
        }
    }

    private fun shortUuidLabel(fullUuid: String): String {
        return if (fullUuid.startsWith("0000") && fullUuid.endsWith("-0000-1000-8000-00805f9b34fb")) {
            fullUuid.substring(4, 8)
        } else {
            fullUuid
        }
    }

    private fun emitDiagnostic(message: String) {
        if (disposed) return
        mainHandler.post {
            if (!disposed) {
                channel.invokeMethod("onDiagnostic", message)
            }
        }
    }

    private fun replySuccessMain(result: MethodChannel.Result, value: Any?) {
        mainHandler.post {
            if (!disposed) {
                result.success(value)
            }
        }
    }

    private fun replyErrorMain(result: MethodChannel.Result, code: String, message: String) {
        mainHandler.post {
            if (!disposed) {
                result.error(code, message, null)
            }
        }
    }
}
