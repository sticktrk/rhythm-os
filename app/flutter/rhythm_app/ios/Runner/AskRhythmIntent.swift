import AppIntents
import Flutter
import Foundation
import shared_preferences_foundation

@available(iOS 16.0, *)
struct AskRhythmIntent: AppIntent {
  static let title: LocalizedStringResource = "Ask Rhythm"
  static let description = IntentDescription(
    "Send your request to Rhythm’s cloud AI Assistant for your selected home. Temporary lighting adjustments run immediately. Review saved changes in Rhythm."
  )
  static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
  static let openAppWhenRun = false

  @Parameter(title: "Lighting request", requestValueDialog: "What would you like?")
  var request: String

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let bridge = AskRhythmBridge.shared
    let original = request
    var reply = try await bridge.ask(original)
    if !reply.rooms.isEmpty {
      let room = try await $request.requestDisambiguation(
        among: reply.rooms.keys.sorted(), dialog: "Which room?")
      guard let reference = reply.rooms[room] else { throw CancellationError() }
      reply = try await bridge.ask(original, room: reference)
    }
    return .result(dialog: "\(reply.text)")
  }
}

@available(iOS 16.0, *)
struct RhythmShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: AskRhythmIntent(),
                phrases: ["Ask \(.applicationName)", "Talk to \(.applicationName)"],
                shortTitle: "Ask Rhythm", systemImageName: "lightbulb")
  }
}

/// One in-flight request per Runner. A cold invocation starts just the Dart
/// assistant. Never let the UI and that isolate open the same Hive boxes.
@MainActor
final class AskRhythmBridge {
  static let shared = AskRhythmBridge()

  struct Reply {
    let text: String
    var rooms: [String: String] = [:]
  }

  private let name = "lighting.rhythm.app/ask"
  private var app: FlutterMethodChannel?
  private var appReady = false
  private var background: FlutterEngine?
  private var waitingForStorage: FlutterResult?
  private var active: FlutterMethodChannel?
  private var pending: (id: String, args: [String: String],
                        continuation: CheckedContinuation<Reply, Error>)?
  private var timeout: Task<Void, Never>?

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: name, binaryMessenger: messenger)
    app = channel
    appReady = false
    channel.setMethodCallHandler { [weak self, weak channel] call, result in
      guard let self, let channel else { result(nil); return }
      switch call.method {
      case "starting" where self.background != nil:
        self.waitingForStorage = result
      case "ready":
        self.appReady = true
        result(nil)
        self.send(on: channel)
      default:
        result(nil)
      }
    }
  }

  func ask(_ text: String, room: String? = nil) async throws -> Reply {
    try Task.checkCancellation()
    guard pending == nil else { return Reply(text: "Rhythm is busy. Try again shortly.") }
    let id = UUID().uuidString.lowercased()
    var args = ["id": id, "text": text]
    args["room"] = room
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending = (id, args, continuation)
        timeout = Task { [weak self] in
          try? await Task.sleep(nanoseconds: 25_000_000_000)
          guard !Task.isCancelled else { return }
          self?.finish(id, reply: nil)
        }
        if let app {
          if appReady { send(on: app) }
        } else {
          startBackground(id)
        }
      }
    } onCancel: {
      Task { @MainActor in self.finish(id, reply: nil, cancelled: true) }
    }
  }

  private func startBackground(_ id: String) {
    let engine = FlutterEngine(name: "ask-rhythm", project: nil, allowHeadlessExecution: true)
    background = engine
    guard engine.run(withEntrypoint: "askRhythmMain"),
          let registrar = engine.registrar(forPlugin: "SharedPreferencesPlugin") else {
      finish(id, reply: nil)
      return
    }
    // Supabase restores its own existing session. No UI, account links,
    // device discovery or extra copies of the user's credentials.
    SharedPreferencesPlugin.register(with: registrar)
    let channel = FlutterMethodChannel(name: name, binaryMessenger: engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      result(nil)
      if call.method == "ready", self?.pending?.id == id {
        self?.send(on: channel)
      }
    }
  }

  private func send(on channel: FlutterMethodChannel) {
    guard let pending, active == nil else { return }
    active = channel
    let id = pending.id
    channel.invokeMethod("ask", arguments: pending.args) { [weak self] value in
      guard let data = value as? [String: Any], let text = data["text"] as? String else {
        self?.finish(id, reply: nil)
        return
      }
      self?.finish(id, reply: Reply(text: text, rooms: data["rooms"] as? [String: String] ?? [:]))
    }
  }

  private func finish(_ id: String, reply: Reply?, cancelled: Bool = false) {
    guard let pending, pending.id == id else { return }
    self.pending = nil
    timeout?.cancel()
    timeout = nil
    if reply == nil { active?.invokeMethod("cancel", arguments: id) }
    if background != nil { active?.setMethodCallHandler(nil) }
    active = nil
    background?.destroyContext()
    background = nil
    waitingForStorage?(nil)
    waitingForStorage = nil
    if cancelled {
      pending.continuation.resume(throwing: CancellationError())
    } else {
      pending.continuation.resume(returning: reply ?? Reply(
        text: "I couldn’t verify that. Check AI Assistant in Rhythm before trying again."))
    }
  }
}
