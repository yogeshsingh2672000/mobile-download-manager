import UIKit
import UniformTypeIdentifiers

/// "Share → MDM": takes the shared link and opens MDM with it
/// (mdm://add?url=…, see SceneDelegate.swift). If iOS doesn't let it open MDM,
/// the link is copied instead, and MDM offers to paste it.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
  private let message = UILabel()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    message.text = "Opening MDM…"
    message.font = .preferredFont(forTextStyle: .headline)
    message.textAlignment = .center
    message.numberOfLines = 0
    message.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(message)
    NSLayoutConstraint.activate([
      message.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
      message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    Task { @MainActor in await handOver() }
  }

  @MainActor private func handOver() async {
    guard let link = await sharedLink() else {
      message.text = "No link to download here."
      return finish(after: 1.5)
    }
    var parts = URLComponents()
    parts.scheme = "mdm"
    parts.host = "add"
    parts.queryItems = [URLQueryItem(name: "url", value: link)]
    if let url = parts.url, await openApp(url) {
      return finish(after: 0)
    }
    UIPasteboard.general.string = link
    message.text = "Link copied. Open MDM and tap Paste."
    finish(after: 2)
  }

  private func finish(after seconds: Double) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      self.extensionContext?.completeRequest(returningItems: nil)
    }
  }

  /// The first web link shared: a link, or one inside shared text.
  private func sharedLink() async -> String? {
    let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
    let providers = items.flatMap { $0.attachments ?? [] }
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
      if let url = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) as? URL,
        url.scheme == "http" || url.scheme == "https"
      {
        return url.absoluteString
      }
    }
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      if let text = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) as? String,
        let link = Self.firstLink(in: text)
      {
        return link
      }
    }
    for item in items {
      if let text = item.attributedContentText?.string, let link = Self.firstLink(in: text) {
        return link
      }
    }
    return nil
  }

  private static func firstLink(in text: String) -> String? {
    let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let match = detector?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    guard let url = match?.url, url.scheme == "http" || url.scheme == "https" else { return nil }
    return url.absoluteString
  }

  /// Share extensions may not open apps directly; the app object further up
  /// the responder chain can, called through the Objective-C runtime.
  @MainActor private func openApp(_ url: URL) async -> Bool {
    let selector = NSSelectorFromString("openURL:options:completionHandler:")
    var responder: UIResponder? = self
    while let r = responder, !(r is UIApplication) {
      responder = r.next
    }
    guard let app = responder, app.responds(to: selector) else { return false }
    typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
    let open = unsafeBitCast(app.method(for: selector), to: Open.self)
    return await withCheckedContinuation { done in
      open(app, selector, url as NSURL, NSDictionary()) { ok in done.resume(returning: ok) }
    }
  }
}
