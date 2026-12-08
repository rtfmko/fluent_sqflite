import Flutter
import UIKit
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // The engine a background task starts registers the plugins too (the secrets store, sqflite).
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // BGAppRefresh tasks: the identifier is the unique name given in Dart and must be listed in Info.plist
    // (BGTaskSchedulerPermittedIdentifiers). Registered before the launch finishes, as BGTaskScheduler requires.
    WorkmanagerPlugin.registerPeriodicTask(withIdentifier: "fluent_sqflite.sync.periodic", earliestBeginInSeconds: NSNumber(value: 15 * 60))
    WorkmanagerPlugin.registerPeriodicTask(withIdentifier: "fluent_secrets.probe.periodic", earliestBeginInSeconds: NSNumber(value: 15 * 60))
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}
