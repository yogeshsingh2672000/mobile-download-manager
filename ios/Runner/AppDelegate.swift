import Flutter
import Photos
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var platform: MdmPlatform?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    platform = MdmPlatform(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// The iPhone half of MDM's `mdm/platform` channel (see platform_bridge.dart).
final class MdmPlatform: NSObject, UIDocumentInteractionControllerDelegate {
  private let channel: FlutterMethodChannel
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var documentController: UIDocumentInteractionController?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "mdm/platform", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "downloadDir":
      result(MdmPlatform.documents.path)
    case "appDataDir":
      result(MdmPlatform.appData.path)
    case "freeSpace":
      result(MdmPlatform.freeSpace())
    case "initialSharedText":
      result(nil)
    case "requestNotifications":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "requestStorage":
      result(true)
    case "serviceUpdate":
      keepRunning()
      result(nil)
    case "serviceStop":
      stopKeepingRunning()
      result(nil)
    case "notify":
      notify(
        id: args["id"] as? Int ?? 0,
        title: args["title"] as? String ?? "",
        text: args["text"] as? String ?? ""
      )
      result(nil)
    case "scanFile":
      result(nil)
    case "openFile":
      result(open(path: args["path"] as? String ?? ""))
    case "shareFile":
      share(path: args["path"] as? String ?? "")
      result(nil)
    case "saveToPhotos":
      saveToPhotos(path: args["path"] as? String ?? "", result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Shown in the Files app under On My iPhone → MDM.
  static var documents: URL {
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
  }

  /// MDM's own data (download list, settings); not shown in Files.
  static var appData: URL {
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("mdm", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func freeSpace() -> Int64? {
    let values = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
  }

  /// Asks iOS for extra time to finish downloads after MDM leaves the screen.
  private func keepRunning() {
    guard backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MDM downloads") { [weak self] in
      self?.stopKeepingRunning()
    }
  }

  private func stopKeepingRunning() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  private func notify(id: Int, title: String, text: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = text
    content.sound = .default
    let request = UNNotificationRequest(identifier: "mdm-\(id)", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  private var topController: UIViewController? {
    let window = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func open(path: String) -> Bool {
    guard topController != nil else { return false }
    let controller = UIDocumentInteractionController(url: URL(fileURLWithPath: path))
    controller.delegate = self
    documentController = controller
    return controller.presentPreview(animated: true)
  }

  func documentInteractionControllerViewControllerForPreview(
    _ controller: UIDocumentInteractionController
  ) -> UIViewController {
    return topController ?? UIViewController()
  }

  private func share(path: String) {
    guard let top = topController else { return }
    let sheet = UIActivityViewController(
      activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = top.view
      popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 40, width: 0, height: 0)
    }
    top.present(sheet, animated: true)
  }

  private func saveToPhotos(path: String, result: @escaping FlutterResult) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DispatchQueue.main.async { result(false) }
        return
      }
      let url = URL(fileURLWithPath: path)
      let isVideo = ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())
      PHPhotoLibrary.shared().performChanges({
        if isVideo {
          _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        } else {
          _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
        }
      }) { ok, _ in
        DispatchQueue.main.async { result(ok) }
      }
    }
  }
}
