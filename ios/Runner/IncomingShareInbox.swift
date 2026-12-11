import Foundation

struct IncomingShareInbox {
  static let appGroup = "group.com.parmscript.trickle"
  private let directory: URL

  init(container: URL) {
    directory = container.appendingPathComponent("IncomingShares", isDirectory: true)
  }

  static func shared() throws -> Self {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroup
    ) else { throw CocoaError(.fileNoSuchFile) }
    return Self(container: container)
  }

  // Consume a share left by the earlier single-item inbox before newer files.
  static func takePendingText() throws -> String? {
    let legacyKey = "incomingShareText"
    if let defaults = UserDefaults(suiteName: appGroup),
      let text = defaults.string(forKey: legacyKey) {
      defaults.removeObject(forKey: legacyKey)
      return text
    }
    return try shared().takeNext()
  }

  func enqueue(_ text: String) throws {
    var inbox = directory
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try inbox.setResourceValues(values)
    let timestamp = Int64(Date().timeIntervalSince1970 * 1_000_000)
    let file = inbox.appendingPathComponent("\(timestamp)-\(UUID().uuidString).txt")
    try text.write(to: file, atomically: true, encoding: .utf8)
  }

  func takeNext() throws -> String? {
    let files: [URL]
    do {
      files = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
      )
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
    guard let first = files.lazy.filter({ $0.pathExtension == "txt" }).min(by: {
      $0.lastPathComponent < $1.lastPathComponent
    }) else { return nil }
    let text = try String(contentsOf: first, encoding: .utf8)
    try FileManager.default.removeItem(at: first)
    return text
  }
}
