package io.github.bassmannate.baffle

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val PLATFORM_CHANNEL = "io.github.bassmannate.baffle/platform"
    }

    private var safBridge: SafUsbBridge? = null
    private var midiBridge: MidiBridge? = null
    private var bleBridge: BleBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        safBridge?.dispose()
        midiBridge?.dispose()
        bleBridge?.dispose()
        val bridge = SafUsbBridge(this)
        safBridge = bridge
        midiBridge = MidiBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        bleBridge = BleBridge(this, flutterEngine.dartExecutor.binaryMessenger)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            PLATFORM_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppFilesDir" -> {
                    result.success(filesDir.absolutePath)
                }
                "getLogExportDir" -> {
                    val exportDir = getExternalFilesDir(null) ?: filesDir
                    result.success(exportDir.absolutePath)
                }
                else -> {
                    if (!bridge.handleMethodCall(call, result)) {
                        result.notImplemented()
                    }
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (safBridge?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (bleBridge?.onRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        bleBridge?.dispose()
        bleBridge = null
        midiBridge?.dispose()
        midiBridge = null
        safBridge?.dispose()
        safBridge = null
        super.onDestroy()
    }
}
