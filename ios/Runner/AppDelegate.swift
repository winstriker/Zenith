import CoreLocation
import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var nativeChannels: NativeChannels?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Lets flutter_local_notifications show reminders and handle their taps.
    UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    // A sync started while the Flutter engine is gone runs on its own engine.
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // Set up at every launch, also when iOS relaunches the app in the
    // background because a watched airport was reached.
    _ = FlightDetectionHost.shared
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    nativeChannels = NativeChannels(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// iOS side of the app's own method channels; MainActivity.kt is the Android
/// one. `zenith/system_colors` is Android only: Dart falls back on its own.
final class NativeChannels: NSObject, UIDocumentPickerDelegate,
  UIDocumentInteractionControllerDelegate
{
  // Pending Dart call waiting for a document picker to return.
  private var pendingResult: FlutterResult?
  private var pendingIsSave = false

  // Kept alive while its preview or menu is on screen.
  private var interaction: UIDocumentInteractionController?
  private var previewHost: UIViewController?

  init(messenger: FlutterBinaryMessenger) {
    super.init()
    FlutterMethodChannel(name: "zenith/flight_detection", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        FlightDetectionHost.shared.handle(call, result: result)
      }
    FlutterMethodChannel(name: "zenith/file_opener", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "open" else { return result(FlutterMethodNotImplemented) }
        guard let path = (call.arguments as? [String: Any])?["path"] as? String else {
          return result(FlutterError(code: "BAD_ARGS", message: "Missing 'path'", details: nil))
        }
        self?.open(URL(fileURLWithPath: path), result: result)
      }
    FlutterMethodChannel(name: "zenith/backup_files", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self else { return }
        switch call.method {
        case "saveAs":
          // The file is already named as Dart wants it saved.
          guard let path = (call.arguments as? [String: Any])?["path"] as? String else {
            return result(FlutterError(code: "BAD_ARGS", message: "Missing 'path'", details: nil))
          }
          let picker = UIDocumentPickerViewController(
            forExporting: [URL(fileURLWithPath: path)], asCopy: true)
          self.present(picker, isSave: true, result: result)
        case "pick":
          // Backups can come back from other apps with odd types; the Dart
          // side validates the content.
          let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item], asCopy: true)
          self.present(picker, isSave: false, result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  private var presenter: UIViewController? {
    let window = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    var top = window?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  // MARK: Backup files

  private func present(
    _ picker: UIDocumentPickerViewController, isSave: Bool, result: @escaping FlutterResult
  ) {
    guard pendingResult == nil else {
      return result(FlutterError(code: "BUSY", message: "A file picker is already open", details: nil))
    }
    guard let presenter else {
      return result(FlutterError(code: "NO_APP", message: "No window to show the picker in", details: nil))
    }
    pendingResult = result
    pendingIsSave = isSave
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let result = pendingResult
    pendingResult = nil
    // A pick is a copy in the app's tmp folder: Dart reads it, then deletes it.
    result?(pendingIsSave ? true : urls.first?.path)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingResult
    pendingResult = nil
    result?(pendingIsSave ? false : nil)
  }

  // MARK: File opener

  private func open(_ url: URL, result: FlutterResult) {
    guard FileManager.default.fileExists(atPath: url.path) else {
      return result(FlutterError(code: "NOT_FOUND", message: "File not found: \(url.path)", details: nil))
    }
    guard let presenter else {
      return result(FlutterError(code: "NO_APP", message: "No window to show the file in", details: nil))
    }
    let controller = UIDocumentInteractionController(url: url)
    controller.delegate = self
    interaction = controller
    previewHost = presenter
    // Quick Look first; the "Open in…" menu for types it can't preview.
    if controller.presentPreview(animated: true)
      || controller.presentOptionsMenu(from: presenter.view.bounds, in: presenter.view, animated: true)
    {
      result(true)
    } else {
      interaction = nil
      previewHost = nil
      result(FlutterError(code: "NO_APP", message: "No app found to open this file", details: nil))
    }
  }

  func documentInteractionControllerViewControllerForPreview(
    _ controller: UIDocumentInteractionController
  ) -> UIViewController {
    previewHost ?? UIViewController()
  }

  func documentInteractionControllerDidEndPreview(_ controller: UIDocumentInteractionController) {
    interaction = nil
    previewHost = nil
  }

  func documentInteractionControllerDidDismissOptionsMenu(_ controller: UIDocumentInteractionController) {
    interaction = nil
    previewHost = nil
  }
}

/// Automatic flight detection, iOS side; FlightDetection.kt is the Android
/// one. Region monitoring around the watched airports and, at one, the
/// `flightDetectionMain` engine, which runs detection with background
/// location.
final class FlightDetectionHost: NSObject, CLLocationManagerDelegate {
  static let shared = FlightDetectionHost()

  private let manager = CLLocationManager()
  private var channel: FlutterMethodChannel?
  // Kept for as long as the app runs: the database the app's engine shares
  // with it may run in an isolate this engine started.
  private var engine: FlutterEngine?
  private var running = false

  override init() {
    super.init()
    manager.delegate = self
  }

  func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    switch call.method {
    case "watch":
      let airports = (call.arguments as? [String: Any])?["airports"] as? [[String: Any]] ?? []
      watch(airports)
      result(nil)
    case "isRunning":
      result(running)
    case "start":
      start()
      result(nil)
    case "stop":
      if running { channel?.invokeMethod("stop", arguments: nil) }
      result(nil)
    case "batteryUnrestricted":
      result(true)
    case "requestBatteryExemption":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func watch(_ airports: [[String: Any]]) {
    guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
    let radius = min(3000, manager.maximumRegionMonitoringDistance)
    // At most 20 regions per app.
    let regions: [CLCircularRegion] = airports.prefix(20).compactMap { airport in
      guard let latitude = airport["latitude"] as? Double,
        let longitude = airport["longitude"] as? Double
      else { return nil }
      let name = airport["name"] as? String ?? ""
      let region = CLCircularRegion(
        center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
        radius: radius,
        identifier: "\(name) \(latitude) \(longitude)")
      region.notifyOnExit = false
      return region
    }
    // Monitoring a region again where the phone already is reports it as
    // entered: only when the airports changed. Regions survive relaunches.
    let current = Set(manager.monitoredRegions.map(\.identifier))
    guard current != Set(regions.map(\.identifier)) else { return }
    manager.monitoredRegions.forEach(manager.stopMonitoring)
    regions.forEach(manager.startMonitoring)
  }

  func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) {
    // Already inside: no entry would be reported.
    manager.requestState(for: region)
  }

  // Also called on every entry.
  func locationManager(
    _ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion
  ) {
    if state == .inside { start() }
  }

  private func start() {
    guard !running else { return }
    running = true
    // A relaunch in the background gets a few seconds: enough for the engine
    // to start location updates, which keep the app running from then on.
    let task = UIApplication.shared.beginBackgroundTask()
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
      UIApplication.shared.endBackgroundTask(task)
    }
    if let channel {
      channel.invokeMethod("start", arguments: nil)
      return
    }
    let engine = FlutterEngine(name: "flight_detection", project: nil, allowHeadlessExecution: true)
    let channel = FlutterMethodChannel(
      name: "zenith/flight_detection_engine", binaryMessenger: engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "done": self?.running = false
      case "recorded": Self.notifyRecorded()
      default: break
      }
      result(nil)
    }
    // Starts a session as it starts.
    engine.run(withEntrypoint: "flightDetectionMain")
    GeneratedPluginRegistrant.register(with: engine)
    self.engine = engine
    self.channel = channel
  }

  private static func notifyRecorded() {
    let content = UNMutableNotificationContent()
    content.title = "Flight recorded"
    content.body = "Tap to complete it and add it to your logbook"
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: "flight_recorded", content: content, trigger: nil))
  }
}
