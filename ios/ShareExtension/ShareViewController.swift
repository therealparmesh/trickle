import Social
import UniformTypeIdentifiers

final class ShareViewController: SLComposeServiceViewController {
  private var attachments: [NSItemProvider] {
    (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
  }

  private let acceptedTypes = [UTType.url.identifier, UTType.plainText.identifier]

  override func isContentValid() -> Bool {
    if !(contentText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
    return attachments.contains { provider in
      acceptedTypes.contains { provider.hasItemConformingToTypeIdentifier($0) }
    }
  }

  override func didSelectPost() {
    Task { @MainActor in
      let comment = (contentText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      var parts = comment.isEmpty ? [] : [comment]
      for attachment in attachments {
        for type in acceptedTypes where attachment.hasItemConformingToTypeIdentifier(type) {
          if let value = await loadSharedValue(from: attachment, type: type), !value.isEmpty {
            parts.append(value)
            break
          }
        }
      }
      guard !parts.isEmpty else {
        extensionContext?.cancelRequest(withError: NSError(
          domain: "com.parmscript.trickle.share", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "The shared text or URL could not be read."]
        ))
        return
      }
      do {
        try IncomingShareInbox.shared().enqueue(parts.joined(separator: "\n"))
        extensionContext?.completeRequest(returningItems: nil)
      } catch {
        extensionContext?.cancelRequest(withError: error)
      }
    }
  }

  override func configurationItems() -> [Any]! { [] }

  override func presentationAnimationDidFinish() {
    super.presentationAnimationDidFinish()
    placeholder = "Feed or website address"
  }

  private func loadSharedValue(from provider: NSItemProvider, type: String) async -> String? {
    return await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: type) { item, _ in
        let value: String? = switch item {
        case let url as URL: url.absoluteString
        case let text as String: text
        case let data as Data: String(data: data, encoding: .utf8)
        default: nil
        }
        continuation.resume(returning: value?.trimmingCharacters(in: .whitespacesAndNewlines))
      }
    }
  }
}
