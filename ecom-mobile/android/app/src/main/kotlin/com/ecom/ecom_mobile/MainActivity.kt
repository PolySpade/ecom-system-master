package com.ecom.ecom_mobile

import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Host activity for the packing-station app.
 *
 * Adds one platform method, `setKeepScreenOn`, so Dart can hold the display
 * awake while the operator is scanning. FLAG_KEEP_SCREEN_ON is used rather
 * than a PowerManager wake lock: it needs no permission, is scoped to this
 * window, and is released automatically by the system if the app dies.
 */
class MainActivity : FlutterActivity() {
    private companion object {
        const val CHANNEL = "com.ecom.ecom_mobile/device"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepScreenOn" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(
                                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                                )
                            } else {
                                window.clearFlags(
                                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                                )
                            }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
