import Flutter
import UIKit

/// Also receives "Share → MDM" (mdm://add?url=…, from ShareExtension).
/// Flutter's own handling runs first (where it has one).
class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions
  ) {
    if FlutterSceneDelegate.instancesRespond(to: #selector(UIWindowSceneDelegate.scene(_:willConnectTo:options:))) {
      super.scene(scene, willConnectTo: session, options: connectionOptions)
    }
    // Dart isn't listening yet: it asks for the link once it has started.
    connectionOptions.urlContexts.forEach { MdmLinks.received($0.url, starting: true) }
  }

  override func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
    if FlutterSceneDelegate.instancesRespond(to: #selector(UIWindowSceneDelegate.scene(_:openURLContexts:))) {
      super.scene(scene, openURLContexts: contexts)
    }
    contexts.forEach { MdmLinks.received($0.url, starting: false) }
  }
}

/// Links shared to MDM: kept until Dart asks (MDM starting), or handed on
/// at once (MDM running).
enum MdmLinks {
  static var onLink: ((String) -> Void)?
  private static var waiting: String?

  static func received(_ url: URL, starting: Bool) {
    guard url.scheme == "mdm",
      let link = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first(where: { $0.name == "url" })?.value
    else { return }
    if !starting, let onLink {
      onLink(link)
    } else {
      waiting = link
    }
  }

  /// The link shared before MDM's screen part was ready, once.
  static func take() -> String? {
    defer { waiting = nil }
    return waiting
  }
}
