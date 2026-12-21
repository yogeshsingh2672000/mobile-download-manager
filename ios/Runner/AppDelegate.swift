import AVFoundation
import CommonCrypto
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
    MdmHandoff.shared.reconnect()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// iOS woke (or started) MDM because background pieces finished.
  override func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    let selector = #selector(UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:))
    if identifier == MdmHandoff.identifier {
      MdmHandoff.shared.wake(completionHandler)
    } else if FlutterAppDelegate.instancesRespond(to: selector) {
      super.application(application, handleEventsForBackgroundURLSession: identifier, completionHandler: completionHandler)
    } else {
      completionHandler()
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    platform = MdmPlatform(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// MDM's downloads while it is off the screen. iOS stops MDM's own
/// connections soon after it leaves the screen, so the unfinished pieces go to
/// iOS's background downloader, which keeps going even when iOS closes MDM.
/// A finished piece goes straight into its download's partial file, or is
/// saved as a file (a stream piece). MDM takes the list back on return
/// (see lib/src/data/handoff.dart).
final class MdmHandoff: NSObject, URLSessionDownloadDelegate {
  static let shared = MdmHandoff()
  static let identifier = "io.github.yogeshsingh2672000.mdm.handoff"

  /// Called on the main thread when every piece has finished.
  var onAllDone: (() -> Void)?
  private var wakeDone: (() -> Void)?

  // Pieces on their way (by "job|index") and finished ones. Kept in a file:
  // iOS may close MDM and start it again just to hand over the results.
  // Only touched on `queue`, where the session's callbacks run too.
  private var pending: [String: [String: Any]] = [:]
  private var finished: [[String: Any]] = []
  private var active = false
  private let queue = DispatchQueue(label: "mdm.handoff")

  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    config.sessionSendsLaunchEvents = true
    config.isDiscretionary = false
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpMaximumConnectionsPerHost = 6
    let callbacks = OperationQueue()
    callbacks.maxConcurrentOperationCount = 1
    callbacks.underlyingQueue = queue
    return URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
  }()

  private static var stateFile: URL { MdmPlatform.appData.appendingPathComponent("handoff.json") }

  private override init() {
    super.init()
    queue.sync { load() }
  }

  /// Connects to pieces from before MDM was closed, so their results arrive.
  func reconnect() {
    _ = session
  }

  func wake(_ completion: @escaping () -> Void) {
    wakeDone = completion
    reconnect()
  }

  /// Starts the pieces (see HandoffPiece in handoff.dart). Called while MDM is
  /// still on the screen: iOS delays pieces started in the background.
  func handOff(_ pieces: [[String: Any]]) -> Int {
    var tasks: [(String, URLRequest)] = []
    var kept: [String: [String: Any]] = [:]
    for piece in pieces {
      guard let job = piece["job"] as? String, let index = piece["index"] as? Int,
        let address = piece["url"] as? String, let url = URL(string: address)
      else { continue }
      var request = URLRequest(url: url)
      for (name, value) in piece["headers"] as? [String: String] ?? [:] {
        request.setValue(value, forHTTPHeaderField: name)
      }
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if let from = piece["from"] as? Int, let to = piece["to"] as? Int {
        request.setValue("bytes=\(from)-\(to - 1)", forHTTPHeaderField: "Range")
      }
      let key = "\(job)|\(index)"
      tasks.append((key, request))
      // What the result needs (not the address or headers).
      kept[key] = piece.filter { ["job", "index", "from", "to", "path", "write", "create"].contains($0.key) }
    }
    queue.sync {
      pending.merge(kept) { _, new in new }
      active = !pending.isEmpty
      save()
    }
    for (key, request) in tasks {
      let task = session.downloadTask(with: request)
      task.taskDescription = key
      task.resume()
    }
    return tasks.count
  }

  /// Stops the pieces still on their way and returns the finished ones.
  func handBack() -> [[String: Any]] {
    let done: [[String: Any]] = queue.sync {
      let done = finished
      finished = []
      pending = [:]
      active = false
      save()
      return done
    }
    session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    return done
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    guard let key = downloadTask.taskDescription, let piece = pending[key] else { return }
    let http = downloadTask.response as? HTTPURLResponse
    let status = http?.statusCode ?? 0
    let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
    var ok: Bool
    if let from = piece["from"] as? Int, let to = piece["to"] as? Int {
      ok = status == 206 && size == to - from && Self.rangeStart(http) == from
    } else {
      ok = (200..<300).contains(status) && size > 0
    }
    if ok {
      do {
        try store(location, piece)
      } catch {
        ok = false
      }
    }
    pending[key] = nil
    if ok {
      finished.append(piece)
    }
    save()
    checkAllDone()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    // Finished pieces were handled above; one still pending here failed.
    guard let key = task.taskDescription, pending[key] != nil else { return }
    pending[key] = nil
    save()
    checkAllDone()
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    DispatchQueue.main.async {
      self.wakeDone?()
      self.wakeDone = nil
    }
  }

  private func checkAllDone() {
    guard active, pending.isEmpty else { return }
    active = false
    save()
    DispatchQueue.main.async {
      if let onAllDone = self.onAllDone {
        onAllDone()
      } else {
        // MDM's screen part isn't running: tell the person to open it.
        let content = UNMutableNotificationContent()
        content.title = "Downloads ready"
        content.body = "Open MDM to finish saving them."
        content.sound = .default
        UNUserNotificationCenter.current().add(
          UNNotificationRequest(identifier: "mdm-handoff", content: content, trigger: nil))
      }
    }
  }

  private func store(_ location: URL, _ piece: [String: Any]) throws {
    guard let path = piece["path"] as? String else { throw CocoaError(.fileNoSuchFile) }
    let target = URL(fileURLWithPath: path)
    let files = FileManager.default
    guard piece["write"] as? Bool == true else {
      try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? files.removeItem(at: target)
      try files.moveItem(at: location, to: target)
      return
    }
    if !files.fileExists(atPath: path) {
      // Only a stream not started yet may get a new partial file; any other
      // missing file means MDM finished or removed that download meanwhile.
      guard piece["create"] as? Bool == true else { throw CocoaError(.fileNoSuchFile) }
      try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      files.createFile(atPath: path, contents: nil)
    }
    let input = try FileHandle(forReadingFrom: location)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: target)
    defer { try? output.close() }
    try output.seek(toOffset: UInt64(piece["from"] as? Int ?? 0))
    while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
      try output.write(contentsOf: chunk)
    }
  }

  /// "bytes 100-199/1000" → 100.
  private static func rangeStart(_ response: HTTPURLResponse?) -> Int? {
    guard let value = response?.value(forHTTPHeaderField: "Content-Range"),
      let range = value.split(separator: " ").last,
      let start = range.split(separator: "-").first
    else { return nil }
    return Int(start)
  }

  private func load() {
    guard let data = try? Data(contentsOf: Self.stateFile),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return }
    pending = json["pending"] as? [String: [String: Any]] ?? [:]
    finished = json["finished"] as? [[String: Any]] ?? []
    active = json["active"] as? Bool ?? false
  }

  private func save() {
    let json: [String: Any] = ["pending": pending, "finished": finished, "active": active]
    if let data = try? JSONSerialization.data(withJSONObject: json) {
      try? data.write(to: Self.stateFile, options: .atomic)
    }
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
    MdmLinks.onLink = { [weak self] link in
      self?.channel.invokeMethod("sharedText", arguments: link)
    }
    MdmHandoff.shared.onAllDone = { [weak self] in
      self?.channel.invokeMethod("handoffDone", arguments: nil)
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
      result(MdmLinks.take())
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
    case "mux":
      mux(
        video: args["video"] as? String ?? "",
        audio: args["audio"] as? String ?? "",
        output: args["output"] as? String ?? "",
        result: result
      )
    case "remuxAudio":
      remuxAudio(input: args["input"] as? String ?? "", output: args["output"] as? String ?? "", result: result)
    case "remux":
      remux(input: args["input"] as? String ?? "", output: args["output"] as? String ?? "", result: result)
    case "aesDecrypt":
      aesDecrypt(args, result: result)
    case "handOff":
      result(MdmHandoff.shared.handOff(args["pieces"] as? [[String: Any]] ?? []))
    case "handBack":
      result(MdmHandoff.shared.handBack())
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

  /// Joins a video stream and a sound stream into one MP4 without re-encoding
  /// (the iPhone's stand-in for FFmpeg).
  private func mux(video: String, audio: String, output: String, result: @escaping FlutterResult) {
    Task {
      do {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: URL(fileURLWithPath: video))
        let audioAsset = AVURLAsset(url: URL(fileURLWithPath: audio))
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
          let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first
        else {
          throw MdmMediaError.message("A stream has no video or no sound.")
        }
        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        guard
          let videoOut = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
          let audioOut = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
          throw MdmMediaError.message("Could not prepare the joined video.")
        }
        try videoOut.insertTimeRange(
          CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)
        videoOut.preferredTransform = try await videoTrack.load(.preferredTransform)
        try audioOut.insertTimeRange(
          CMTimeRange(start: .zero, duration: CMTimeMinimum(videoDuration, audioDuration)),
          of: audioTrack, at: .zero)
        try await MdmPlatform.export(composition, to: output, type: .mp4)
        DispatchQueue.main.async { result(true) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "media", message: "Joining failed: \(error.localizedDescription)", details: nil))
        }
      }
    }
  }

  /// Rewrites an MP4 kept in fragments (streams) as a normal MP4, without re-encoding.
  private func remux(input: String, output: String, result: @escaping FlutterResult) {
    Task {
      do {
        try await MdmPlatform.export(AVURLAsset(url: URL(fileURLWithPath: input)), to: output, type: .mp4)
        DispatchQueue.main.async { result(true) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "media", message: "Finishing the video failed: \(error.localizedDescription)", details: nil))
        }
      }
    }
  }

  private let crypto = DispatchQueue(label: "mdm.aes", qos: .userInitiated, attributes: .concurrent)

  /// AES-128-CBC without padding removal (stream pieces), with Apple's
  /// CommonCrypto, which uses the processor's AES instructions.
  private func aesDecrypt(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let data = (args["data"] as? FlutterStandardTypedData)?.data,
      let key = (args["key"] as? FlutterStandardTypedData)?.data,
      let iv = (args["iv"] as? FlutterStandardTypedData)?.data,
      key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128, data.count % kCCBlockSizeAES128 == 0
    else {
      result(nil)
      return
    }
    crypto.async {
      var out = Data(count: data.count)
      var written = 0
      let status = out.withUnsafeMutableBytes { outBytes in
        data.withUnsafeBytes { dataBytes in
          key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
              CCCrypt(
                CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                dataBytes.baseAddress, data.count, outBytes.baseAddress, data.count, &written)
            }
          }
        }
      }
      DispatchQueue.main.async {
        result(status == kCCSuccess ? FlutterStandardTypedData(bytes: out.prefix(written)) : nil)
      }
    }
  }

  /// Rewrites sound stored in pieces as a normal M4A, without re-encoding.
  private func remuxAudio(input: String, output: String, result: @escaping FlutterResult) {
    Task {
      do {
        try await MdmPlatform.export(AVURLAsset(url: URL(fileURLWithPath: input)), to: output, type: .m4a)
        DispatchQueue.main.async { result(true) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "media", message: "Finishing the sound failed: \(error.localizedDescription)", details: nil))
        }
      }
    }
  }

  private static func export(_ asset: AVAsset, to output: String, type: AVFileType) async throws {
    let url = URL(fileURLWithPath: output)
    try? FileManager.default.removeItem(at: url)
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
      throw MdmMediaError.message("This kind of video can't be saved on iPhone.")
    }
    session.outputURL = url
    session.outputFileType = type
    session.shouldOptimizeForNetworkUse = false
    await session.export()
    if session.status != .completed {
      throw session.error ?? MdmMediaError.message("Export stopped (\(session.status.rawValue)).")
    }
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

enum MdmMediaError: LocalizedError {
  case message(String)

  var errorDescription: String? {
    switch self {
    case .message(let text): return text
    }
  }
}
