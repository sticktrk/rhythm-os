import AppIntents
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  @MainActor
  func testVoiceShortcutCanRunWithoutOpeningTheApp() {
    guard #available(iOS 16.0, *) else { return }
    XCTAssertFalse(AskRhythmIntent.openAppWhenRun)
    XCTAssertEqual(AskRhythmIntent.authenticationPolicy, .requiresAuthentication)
    XCTAssertEqual(RhythmShortcuts.appShortcuts.count, 1)
  }

  @MainActor
  func testVoiceBridgeStartsDartWithoutAView() async throws {
    // A blank request returns before opening account or lighting storage.
    let bridge = AskRhythmBridge()
    for _ in 0..<2 {
      let reply = try await bridge.ask(" ")
      XCTAssertEqual(reply.text, "Please try a short lighting request.")
      XCTAssertTrue(reply.rooms.isEmpty)
    }
  }

  @MainActor
  func testVoiceBridgeReusesRunningApp() async throws {
    let reply = try await AskRhythmBridge.shared.ask(" ")
    XCTAssertEqual(reply.text, "Please try a short lighting request.")
    XCTAssertTrue(reply.rooms.isEmpty)
  }
}
