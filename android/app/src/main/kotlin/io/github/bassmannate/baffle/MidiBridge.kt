package io.github.bassmannate.baffle

import android.content.Context
import android.content.pm.PackageManager
import android.media.midi.MidiDevice
import android.media.midi.MidiDeviceInfo
import android.media.midi.MidiInputPort
import android.media.midi.MidiManager
import android.media.midi.MidiOutputPort
import android.media.midi.MidiReceiver
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Zero-dependency Android MidiManager USB-MIDI bridge exposed over
 * `MethodChannel("baffle/midi")`.
 *
 * Handles asynchronous device opening on a dedicated HandlerThread, SysEx
 * reassembly across fragmented `onSend` callbacks, unplug notifications, and
 * main-thread marshaling of all Flutter channel invocations.
 */
class MidiBridge(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    companion object {
        const val CHANNEL_NAME = "baffle/midi"
        private const val MAX_SYSEX_BYTES = 16384
    }

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val sysexLock = Any()
    private val sysexBuffer = ByteArrayOutputStream(512)
    private var inSysEx = false

    private var handlerThread: HandlerThread? = null
    private var bgHandler: Handler? = null

    private var midiManager: MidiManager? = null
    private var deviceCallback: MidiManager.DeviceCallback? = null

    private var activeDeviceId: Int? = null
    private var activeDevice: MidiDevice? = null
    private var activeOutputPort: MidiOutputPort? = null // device -> app (read)
    private var activeInputPort: MidiInputPort? = null // app -> device (write)
    private var activeReceiver: MidiReceiver? = null

    @Volatile
    private var disposed = false

    init {
        if (hasMidiSupport()) {
            midiManager = context.getSystemService(Context.MIDI_SERVICE) as? MidiManager
        }
        channel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        closePortInternal(emitDisconnect = false, reason = "")
        unregisterDeviceCallback()
        quitBackgroundThread()
    }

    private fun hasMidiSupport(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_MIDI)
    }

    private fun ensureBgHandler(): Handler {
        val existing = bgHandler
        if (existing != null && handlerThread?.isAlive == true) {
            return existing
        }
        val thread = HandlerThread("baffle-midi")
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
        if (thread != null) {
            thread.quitSafely()
        }
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> {
                result.success(hasMidiSupport() && midiManager != null)
            }
            "listPorts" -> {
                handleListPorts(result)
            }
            "openPort" -> {
                handleOpenPort(call, result)
            }
            "closePort" -> {
                closePortInternal(emitDisconnect = false, reason = "")
                result.success(null)
            }
            "sendSysEx" -> {
                handleSendSysEx(call, result)
            }
            else -> {
                result.notImplemented()
            }
        }
    }

    private fun queryMidiDevices(manager: MidiManager): List<MidiDeviceInfo> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            manager.getDevicesForTransport(MidiManager.TRANSPORT_MIDI_BYTE_STREAM).toList()
        } else {
            @Suppress("DEPRECATION")
            manager.devices.toList()
        }
    }

    private fun formatDeviceName(info: MidiDeviceInfo): String {
        val props = info.properties
        val product = props.getString(MidiDeviceInfo.PROPERTY_PRODUCT)?.trim()
        val name = props.getString(MidiDeviceInfo.PROPERTY_NAME)?.trim()
        val manufacturer = props.getString(MidiDeviceInfo.PROPERTY_MANUFACTURER)?.trim()

        val primary = when {
            !name.isNullOrEmpty() -> name
            !product.isNullOrEmpty() -> product
            !manufacturer.isNullOrEmpty() -> manufacturer
            else -> "MIDI Device ${info.id}"
        }
        return if (!manufacturer.isNullOrEmpty() &&
            !primary.contains(manufacturer, ignoreCase = true)
        ) {
            "$manufacturer $primary"
        } else {
            primary
        }
    }

    private fun handleListPorts(result: MethodChannel.Result) {
        val manager = midiManager
        if (!hasMidiSupport() || manager == null) {
            result.success(emptyList<Map<String, Any>>())
            return
        }

        val entries = mutableListOf<Map<String, Any>>()
        for (info in queryMidiDevices(manager)) {
            val outPorts = info.ports.filter { it.type == MidiDeviceInfo.PortInfo.TYPE_OUTPUT }
            val inPorts = info.ports.filter { it.type == MidiDeviceInfo.PortInfo.TYPE_INPUT }
            val baseName = formatDeviceName(info)

            val pairCount = minOf(outPorts.size, inPorts.size)
            for (i in 0 until pairCount) {
                val outPort = outPorts[i]
                val inPort = inPorts[i]
                val portLabel = outPort.name?.trim()?.takeIf { it.isNotEmpty() }
                    ?: inPort.name?.trim()?.takeIf { it.isNotEmpty() }
                val displayName = when {
                    pairCount == 1 && portLabel == null -> baseName
                    portLabel != null && !baseName.contains(portLabel, ignoreCase = true) ->
                        "$baseName $portLabel"
                    pairCount > 1 -> "$baseName (${i + 1})"
                    else -> baseName
                }
                entries.add(
                    mapOf(
                        "id" to "${info.id}:${outPort.portNumber}:${inPort.portNumber}",
                        "name" to displayName,
                        "isInput" to true,
                        "isOutput" to true,
                    ),
                )
            }
        }
        result.success(entries)
    }

    private fun handleOpenPort(call: MethodCall, result: MethodChannel.Result) {
        val manager = midiManager
        if (!hasMidiSupport() || manager == null) {
            result.error("notSupported", "Android MIDI API is not available on this device.", null)
            return
        }

        val portId = call.argument<String>("portId")?.trim()
        if (portId.isNullOrEmpty()) {
            result.error("invalidArgs", "openPort requires string argument 'portId'.", null)
            return
        }

        val parts = portId.split(":")
        if (parts.size != 3) {
            result.error("portNotFound", "Invalid Android MIDI port identifier '$portId'.", null)
            return
        }
        val deviceId = parts[0].toIntOrNull()
        val outPortNumber = parts[1].toIntOrNull()
        val inPortNumber = parts[2].toIntOrNull()
        if (deviceId == null || outPortNumber == null || inPortNumber == null) {
            result.error("portNotFound", "Invalid Android MIDI port identifier '$portId'.", null)
            return
        }

        val targetInfo = queryMidiDevices(manager).firstOrNull { it.id == deviceId }
        if (targetInfo == null) {
            result.error("portNotFound", "MIDI device '$portId' was not found or is disconnected.", null)
            return
        }

        closePortInternal(emitDisconnect = false, reason = "")

        val handler = ensureBgHandler()
        ensureDeviceCallbackRegistered(manager, handler)

        val completed = AtomicBoolean(false)
        fun replySuccess() {
            if (completed.compareAndSet(false, true)) {
                mainHandler.post {
                    if (!disposed) {
                        result.success(null)
                    }
                }
            }
        }

        fun replyError(code: String, message: String) {
            if (completed.compareAndSet(false, true)) {
                mainHandler.post {
                    if (!disposed) {
                        result.error(code, message, null)
                    }
                }
            }
        }

        manager.openDevice(
            targetInfo,
            { device ->
                if (disposed) {
                    try {
                        device?.close()
                    } catch (_: Exception) {
                    }
                    return@openDevice
                }
                if (device == null) {
                    replyError("openFailed", "Android MidiManager failed to open device '$portId'.")
                    return@openDevice
                }

                // Device OUTPUT port streams bytes from pedal to app (read).
                // Device INPUT port receives bytes from app to pedal (write).
                val outPort = device.openOutputPort(outPortNumber)
                val inPort = device.openInputPort(inPortNumber)
                if (outPort == null || inPort == null) {
                    try {
                        outPort?.close()
                    } catch (_: Exception) {
                    }
                    try {
                        inPort?.close()
                    } catch (_: Exception) {
                    }
                    try {
                        device.close()
                    } catch (_: Exception) {
                    }
                    replyError(
                        "portBusy",
                        "MIDI port '$portId' is busy or unavailable (close any other MIDI app holding the pedal).",
                    )
                    return@openDevice
                }

                val receiver = object : MidiReceiver() {
                    override fun onSend(msg: ByteArray, offset: Int, count: Int, timestamp: Long) {
                        processIncomingBytes(msg, offset, count)
                    }
                }

                synchronized(this@MidiBridge) {
                    activeDeviceId = deviceId
                    activeDevice = device
                    activeOutputPort = outPort
                    activeInputPort = inPort
                    activeReceiver = receiver
                }
                resetSysExBuffer()
                outPort.connect(receiver)
                replySuccess()
            },
            handler,
        )
    }

    private fun handleSendSysEx(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        if (bytes == null || bytes.size < 2 ||
            (bytes.first().toInt() and 0xFF) != 0xF0 ||
            (bytes.last().toInt() and 0xFF) != 0xF7
        ) {
            result.error("invalidArgs", "sendSysEx payload must be a complete F0...F7 message.", null)
            return
        }

        val inputPort = synchronized(this) { activeInputPort }
        if (inputPort == null) {
            result.error("portClosed", "MIDI output port is not open.", null)
            return
        }

        val handler = ensureBgHandler()
        handler.post {
            try {
                inputPort.send(bytes, 0, bytes.size)
                mainHandler.post {
                    if (!disposed) {
                        result.success(null)
                    }
                }
            } catch (e: IOException) {
                closePortInternal(
                    emitDisconnect = true,
                    reason = "MIDI device disconnected during send: ${e.message ?: "I/O error"}",
                )
                mainHandler.post {
                    if (!disposed) {
                        result.error("sendFailed", "Failed to send SysEx: ${e.message ?: "I/O error"}", null)
                    }
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (!disposed) {
                        result.error("sendFailed", "Failed to send SysEx: ${e.message ?: e.toString()}", null)
                    }
                }
            }
        }
    }

    private fun ensureDeviceCallbackRegistered(manager: MidiManager, handler: Handler) {
        if (deviceCallback != null) {
            return
        }
        val callback = object : MidiManager.DeviceCallback() {
            override fun onDeviceRemoved(device: MidiDeviceInfo) {
                val activeId = synchronized(this@MidiBridge) { activeDeviceId }
                if (activeId != null && activeId == device.id) {
                    closePortInternal(
                        emitDisconnect = true,
                        reason = "MIDI device disconnected.",
                    )
                }
            }
        }
        deviceCallback = callback
        manager.registerDeviceCallback(callback, handler)
    }

    private fun unregisterDeviceCallback() {
        val manager = midiManager
        val callback = deviceCallback
        deviceCallback = null
        if (manager != null && callback != null) {
            try {
                manager.unregisterDeviceCallback(callback)
            } catch (_: Exception) {
            }
        }
    }

    private fun resetSysExBuffer() {
        synchronized(sysexLock) {
            sysexBuffer.reset()
            inSysEx = false
        }
    }

    private fun processIncomingBytes(data: ByteArray, offset: Int, count: Int) {
        val completed = mutableListOf<ByteArray>()
        synchronized(sysexLock) {
            val end = minOf(offset + count, data.size)
            for (i in offset until end) {
                val b = data[i].toInt() and 0xFF
                // Real-time MIDI bytes (0xF8..0xFF) may legally interleave inside SysEx.
                if (b >= 0xF8) {
                    continue
                }
                when {
                    b == 0xF0 -> {
                        sysexBuffer.reset()
                        sysexBuffer.write(b)
                        inSysEx = true
                    }
                    b == 0xF7 -> {
                        if (inSysEx) {
                            sysexBuffer.write(b)
                            completed.add(sysexBuffer.toByteArray())
                            sysexBuffer.reset()
                            inSysEx = false
                        }
                    }
                    b >= 0x80 -> {
                        sysexBuffer.reset()
                        inSysEx = false
                    }
                    inSysEx -> {
                        if (sysexBuffer.size() >= MAX_SYSEX_BYTES) {
                            sysexBuffer.reset()
                            inSysEx = false
                        } else {
                            sysexBuffer.write(b)
                        }
                    }
                }
            }
        }

        if (completed.isNotEmpty()) {
            mainHandler.post {
                if (disposed) return@post
                for (msg in completed) {
                    channel.invokeMethod("onSysEx", msg)
                }
            }
        }
    }

    private fun closePortInternal(emitDisconnect: Boolean, reason: String) {
        val outPort: MidiOutputPort?
        val inPort: MidiInputPort?
        val device: MidiDevice?
        val receiver: MidiReceiver?

        synchronized(this) {
            outPort = activeOutputPort
            inPort = activeInputPort
            device = activeDevice
            receiver = activeReceiver
            activeDeviceId = null
            activeOutputPort = null
            activeInputPort = null
            activeDevice = null
            activeReceiver = null
        }

        resetSysExBuffer()

        if (outPort != null && receiver != null) {
            try {
                outPort.disconnect(receiver)
            } catch (_: Exception) {
            }
        }
        try {
            outPort?.close()
        } catch (_: Exception) {
        }
        try {
            inPort?.close()
        } catch (_: Exception) {
        }
        try {
            device?.close()
        } catch (_: Exception) {
        }

        if (emitDisconnect && !disposed) {
            mainHandler.post {
                if (!disposed) {
                    channel.invokeMethod(
                        "onDisconnected",
                        reason.ifEmpty { "MIDI device disconnected." },
                    )
                }
            }
        }
    }
}

