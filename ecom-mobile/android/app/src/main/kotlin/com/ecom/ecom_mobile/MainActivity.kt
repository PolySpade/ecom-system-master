package com.ecom.ecom_mobile

import android.os.Build
import android.os.Bundle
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
 *
 * Also opts the window into the display cutout area so the camera feed
 * really does reach every edge. Without this the system letterboxes the
 * window away from the notch, which on a landscape station display shows
 * up as a black band down one side of an otherwise full-screen feed.
 */
class MainActivity : FlutterActivity() {
    private companion object {
        const val CHANNEL = "com.ecom.ecom_mobile/device"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // SHORT_EDGES, not ALWAYS: the feed may extend into the cutout on
        // the short edges, which is where a phone's notch lives, while the
        // system still keeps content clear of the long edges. The attribute
        // only exists from API 28, and the app supports 24.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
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
