import Flutter
import UIKit

/// Host app delegate for the packing-station app.
///
/// Adds one platform method, `setKeepScreenOn`, so Dart can hold the display
/// awake while the operator is scanning (the iOS counterpart of
/// MainActivity.kt's FLAG_KEEP_SCREEN_ON). Without it the auto-lock timer
/// locks the phone between scans, iOS suspends the app, and the camera -
/// and any in-progress recording - stops.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let deviceChannelName = "com.ecom.ecom_mobile/device"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: deviceChannelName,
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "setKeepScreenOn":
        let args = call.arguments as? [String: Any]
        let enabled = args?["enabled"] as? Bool ?? false
        // The idle timer is app-wide and resets itself when the app exits,
        // so nothing needs releasing on teardown.
        DispatchQueue.main.async {
          UIApplication.shared.isIdleTimerDisabled = enabled
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
