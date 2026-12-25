import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Without a delegate, iOS drops a notification that arrives while the app
    // is open. FlutterAppDelegate passes it on to flutter_local_notifications,
    // which shows it, as that plugin's iOS setup asks.
    UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Register custom MethodChannel plugins
    RawDecoderPlugin.register(
      with: engineBridge.pluginRegistry.registrar(forPlugin: "RawDecoderPlugin")!
    )
    VideoDiagnosticsPlugin.register(
      with: engineBridge.pluginRegistry.registrar(forPlugin: "VideoDiagnosticsPlugin")!
    )
    VideoFrameCheckPlugin.register(
      with: engineBridge.pluginRegistry.registrar(forPlugin: "VideoFrameCheckPlugin")!
    )
    BackupExclusionPlugin.register(
      with: engineBridge.pluginRegistry.registrar(forPlugin: "BackupExclusionPlugin")!
    )
  }
}

/// Keeps the downloaded model folders out of iCloud backups: they can be
/// downloaded again, and Apple's storage guidelines ask apps to exclude such
/// files. Called by ModelService after a download ('exclude', {path}).
class BackupExclusionPlugin: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.agelapse/backup_exclusion",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(BackupExclusionPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "exclude" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let args = call.arguments as? [String: Any],
      let path = args["path"] as? String
    else {
      result(FlutterError(code: "bad_args", message: "path missing", details: nil))
      return
    }
    var url = URL(fileURLWithPath: path, isDirectory: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do {
      try url.setResourceValues(values)
      result(nil)
    } catch {
      result(FlutterError(code: "failed", message: error.localizedDescription, details: nil))
    }
  }
}
