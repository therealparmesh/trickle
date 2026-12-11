import Foundation
import XCTest

final class RunnerTests: XCTestCase {

  func testIncomingSharesSurviveReopeningInOrder() throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: container) }
    let writer = IncomingShareInbox(container: container)
    XCTAssertNil(try writer.takeNext())
    try writer.enqueue("first")
    try writer.enqueue("second")
    let reader = IncomingShareInbox(container: container)
    XCTAssertEqual(try reader.takeNext(), "first")
    XCTAssertEqual(try reader.takeNext(), "second")
    XCTAssertNil(try reader.takeNext())
  }

  func testPublishedBundleMetadata() throws {
    let productsDirectory = Bundle(for: RunnerTests.self).bundleURL.deletingLastPathComponent()
    let appBundle = try XCTUnwrap(
      Bundle(url: productsDirectory.appendingPathComponent("Runner.app"))
    )

    XCTAssertEqual(appBundle.bundleIdentifier, "com.parmscript.trickle")
    XCTAssertEqual(
      appBundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
      "trickle"
    )
  }
}
