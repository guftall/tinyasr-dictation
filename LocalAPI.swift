import AVFoundation
import AppKit
import CryptoKit
import Security
import SwiftUI
import Transport

private typealias Object = [String: Any]
private func json(_ value: Object) -> Data {
  (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data()
}
private struct Problem: Error {
  let code: Int
  let message: String
  init(_ message: String, _ code: Int = 400) {
    self.message = message
    self.code = code
  }
  var body: Object {
    [
      "message": message, "type": code >= 500 ? "server_error" : "invalid_request_error",
      "code": "tinyasr_\(code)",
    ]
  }
}
private func problem(_ error: Error) -> Problem {
  error as? Problem ?? Problem("Could not decode audio or run the selected model.")
}

extension RemoteModel {
  var apiID: String {
    isImported
      ? "imported-"
        + SHA256.hash(data: Data(name.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
      : code
  }
}

private struct Entry {
  let model: RemoteModel
  let title: String
  let engine: Recognizer?
  let primary: Bool
  let secondary: Bool
  var description: Object {
    var result: Object = [
      "id": model.apiID, "object": "model", "created": 0, "owned_by": "tinyasr", "name": title,
      "loaded": engine != nil, "default": primary, "secondary": secondary,
    ]
    if let engine { result["languages"] = engine.languages }
    return result
  }
}

private final class Lease {
  static let gate = DispatchSemaphore(value: 1)
  private let held: Bool
  init() throws {
    held = Self.gate.wait(timeout: .now()) == .success
    if !held { throw Problem("Another transcription is in progress.", 429) }
  }
  deinit { if held { Self.gate.signal() } }
}

private struct Catalog {
  let entries: () -> [Entry]
  func model(_ id: String) throws -> Entry {
    guard
      let item = entries().first(where: {
        id == "default" ? $0.primary : id == "secondary" ? $0.secondary : $0.model.apiID == id
      })
    else {
      throw Problem("Model unavailable. Use an installed ID from GET /v1/models.", 404)
    }
    return item
  }
  func load(_ id: String, _ language: String) throws -> (Recognizer, String) {
    let item = try model(id)
    let engine = try item.engine ?? Recognizer(path: ModelLibrary.path(for: item.model.name))
    let code = language == "auto" ? "" : language
    guard code.isEmpty || engine.languages.contains(code) else {
      throw Problem(
        "Unsupported language. Choose auto or " + engine.languages.joined(separator: ", ") + ".")
    }
    return (engine, code)
  }
}

private struct Upload {
  var fields = [String: String]()
  var file = Data()
  init(_ type: String, _ data: Data) throws {
    let parts = type.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.first?.lowercased() == "multipart/form-data",
      let marker = parts.dropFirst().first(where: { $0.lowercased().hasPrefix("boundary=") })
    else {
      throw Problem("Use multipart/form-data with a file and model.")
    }
    let boundary = String(marker.dropFirst(9)).trimmingCharacters(
      in: CharacterSet(charactersIn: "\""))
    guard (1...70).contains(boundary.utf8.count), data.starts(with: Data("--\(boundary)\r\n".utf8))
    else { throw Problem("Invalid boundary.") }
    let separator = Data("\r\n--\(boundary)".utf8)
    var offset = separator.count
    for _ in 0..<12 {
      guard offset < data.count,
        let split = data.range(
          of: Data("\r\n\r\n".utf8), in: offset..<min(data.count, offset + 8192)),
        let header = String(data: data[offset..<split.lowerBound], encoding: .utf8),
        let field = header.range(of: #"(?i);\s*name="[a-z_]+""#, options: .regularExpression),
        let end = data.range(of: separator, in: split.upperBound..<data.count)
      else { throw Problem("Invalid multipart body.") }
      let name = String(header[field].split(separator: "\"")[1])
      let bytes = data[split.upperBound..<end.lowerBound]
      if name == "file" {
        guard file.isEmpty, !bytes.isEmpty, bytes.count <= 25 * 1024 * 1024 else {
          throw Problem("Supply one audio file up to 25 MiB.", 413)
        }
        file = Data(bytes)
      } else {
        guard ["model", "language", "response_format", "stream"].contains(name),
          fields[name] == nil, bytes.count <= 256, let value = String(data: bytes, encoding: .utf8)
        else { throw Problem("Unsupported or duplicate transcription parameter.") }
        fields[name] = value
      }
      offset = end.upperBound
      if data[offset...].starts(with: [45, 45]) {
        guard !file.isEmpty, fields["model"] != nil else {
          throw Problem("Provide file and model.")
        }
        return
      }
      guard data[offset...].starts(with: [13, 10]) else { throw Problem("Invalid delimiter.") }
      offset += 2
    }
    throw Problem("Too many fields.")
  }
}

private final class Deltas {
  private var sent = ""
  private var previousDraft = ""

  func updateLive(_ draft: String, committed: String, _ emit: (String) -> Void) {
    update(committed, emit)
    guard draft != previousDraft else { return }
    defer { previousDraft = draft }
    // Standard deltas only append. Hold back the changing last word and
    // require agreement across two distinct recognizer hypotheses.
    let shared = draft.commonPrefix(with: previousDraft)
    guard let boundary = shared.lastIndex(where: { $0.isWhitespace }) else { return }
    update(String(shared[..<boundary]), emit)
  }

  func update(_ text: String, _ emit: (String) -> Void) {
    guard text.hasPrefix(sent), text != sent else { return }
    let delta = String(text.dropFirst(sent.count))
    sent = text
    emit(delta)
  }
}

private func transcribe(_ upload: Upload, _ catalog: Catalog, _ response: Response) throws {
  let format = upload.fields["response_format"] ?? "json"
  let flag = upload.fields["stream"] ?? "false"
  let streaming = flag == "true"
  guard ["true", "false"].contains(flag), format == "json" || (format == "text" && !streaming)
  else {
    throw Problem("Use json, or text without streaming. Set stream to true or false.")
  }
  let lease = try Lease()
  defer { withExtendedLifetime(lease) {} }
  let (engine, language) = try catalog.load(
    upload.fields["model"]!, upload.fields["language"] ?? "")
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  guard
    FileManager.default.createFile(
      atPath: url.path, contents: upload.file, attributes: [.posixPermissions: 0o600])
  else { throw Problem("Cannot stage audio.", 500) }
  defer { try? FileManager.default.removeItem(at: url) }
  let file = try AVAudioFile(forReading: url)
  try FileManager.default.removeItem(at: url)
  let input = file.processingFormat
  guard file.length > 0, (8000...192000).contains(input.sampleRate),
    (1...8).contains(input.channelCount),
    Double(file.length) <= input.sampleRate * 1800
  else { throw Problem("Expected up to 30 minutes of audio at 8–192 kHz with 1–8 channels.") }
  let stream = try RecognitionStream(recognizer: engine, language: language, format: input)
  let deltas = Deltas()
  func event(_ object: Object) {
    response.write(Data("data: ".utf8) + json(object) + Data("\n\n".utf8))
  }
  func emit(_ delta: String) { event(["type": "transcript.text.delta", "delta": delta]) }
  if streaming { response.start(200, "text/event-stream") }
  do {
    while file.framePosition < file.length {
      guard response.connected else { return }
      guard let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096) else {
        throw Problem("Invalid audio.")
      }
      try file.read(into: buffer, frameCount: 4096)
      if buffer.frameLength == 0 { break }
      _ = try stream.push(buffer)
      if streaming { deltas.update(stream.committedText, emit) }
    }
    let final = try stream.finish()
    if streaming {
      deltas.update(final, emit)
      event(["type": "transcript.text.done", "text": final])
      response.write(Data("data: [DONE]\n\n".utf8))
      response.end()
    } else if format == "text" {
      response.send(200, Data(final.utf8), type: "text/plain; charset=utf-8")
    } else {
      response.send(200, json(["text": final]))
    }
  } catch {
    if !streaming { throw error }
    event(["type": "error", "error": problem(error).body])
    response.end()
  }
}

private func route(
  _ method: String, _ uri: String, _ contentType: String, _ body: Data, _ response: Response,
  _ catalog: Catalog
) {
  let path = uri.components(separatedBy: "?")[0]
  do {
    switch (method, path) {
    case ("GET", "/health"): response.send(200, json(["status": "ok"]))
    case ("GET", "/v1/models"):
      response.send(
        200, json(["object": "list", "data": catalog.entries().map { $0.description }]))
    case ("GET", let path) where path.hasPrefix("/v1/models/"):
      let entry = try catalog.model(String(path.dropFirst("/v1/models/".count)))
      var info = entry.description
      if entry.engine == nil {
        let lease = try Lease()
        defer { withExtendedLifetime(lease) {} }
        info["languages"] = try Recognizer(path: ModelLibrary.path(for: entry.model.name)).languages
      }
      response.send(200, json(info))
    case ("POST", "/v1/audio/transcriptions"):
      try transcribe(Upload(contentType, body), catalog, response)
    default: throw Problem("Unknown endpoint.", 404)
    }
  } catch {
    let e = problem(error)
    response.send(e.code, json(["error": e.body]))
  }
}

private final class Realtime {
  let catalog: Catalog
  let activity: Activity
  let sessionID = "sess_" + UUID().uuidString
  var item = "item_" + UUID().uuidString
  var previous: String?
  var model = "default"
  var language = ""
  var preview = false
  var lastPreview = ""
  var samples = 0
  var lease: Lease?
  var stream: RecognitionStream?
  var deltas = Deltas()
  let format = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
  var session: Object {
    let config: Object = [
      "format": ["type": "audio/pcm", "rate": 24000],
      "transcription": ["model": model, "language": language.isEmpty ? NSNull() as Any : language],
      "turn_detection": NSNull(),
    ]
    return [
      "id": sessionID, "type": "transcription", "object": "realtime.session",
      "audio": ["input": config],
    ]
  }
  init(
    _ catalog: Catalog, _ uri: String, _ send: @escaping (Data) -> Void,
    _ activity: @escaping Activity
  ) {
    self.catalog = catalog
    self.activity = activity
    let query = URLComponents(string: uri)?.queryItems ?? []
    if let id = query.first(where: { $0.name == "model" })?.value { model = id }
    preview = query.contains { $0.name == "preview" && $0.value == "1" }
    event("session.created", ["session": session], send)
  }
  func event(_ type: String, _ fields: Object, _ send: (Data) -> Void) {
    var object = fields
    object["type"] = type
    object["event_id"] = "event_" + UUID().uuidString
    send(json(object))
  }
  func reset() {
    stream = nil
    lease = nil
    samples = 0
    lastPreview = ""
    deltas = Deltas()
    item = "item_" + UUID().uuidString
  }
  func configure(_ message: Object) throws {
    guard stream == nil, let s = message["session"] as? Object,
      (s["type"] as? String ?? "transcription") == "transcription",
      let input = (s["audio"] as? Object)?["input"] as? Object,
      let settings = input["transcription"] as? Object,
      settings.keys.allSatisfy({ ["model", "language"].contains($0) }),
      input.keys.allSatisfy({
        ["format", "transcription", "turn_detection", "noise_reduction"].contains($0)
      }),
      input["turn_detection"] == nil || input["turn_detection"] is NSNull,
      input["noise_reduction"] == nil || input["noise_reduction"] is NSNull
    else {
      throw Problem(
        "Use a transcription session with audio.input.transcription and manual commits. Finish or clear pending audio first."
      )
    }
    if let value = input["format"] {
      guard let f = value as? Object, f["type"] as? String == "audio/pcm",
        f["rate"] as? Int == 24000
      else { throw Problem("Expected mono PCM16 at 24000 Hz.") }
    }
    guard settings["model"] == nil || settings["model"] is String,
      settings["language"] == nil || settings["language"] is NSNull
        || settings["language"] is String
    else { throw Problem("Expected model and language codes.") }
    let id = settings["model"] as? String ?? model
    let code = settings["language"] as? String ?? ""
    let selected = try catalog.model(id)
    if !code.isEmpty && code != "auto" {
      if let engine = selected.engine {
        guard engine.languages.contains(code) else {
          throw Problem("Unsupported language for this model.")
        }
      } else {
        let slot = try Lease()
        defer { withExtendedLifetime(slot) {} }
        _ = try catalog.load(id, code)
      }
    }
    model = id
    language = code
  }
  func receive(_ data: Data, _ send: @escaping (Data) -> Void) {
    func emit(_ delta: String) {
      event(
        "conversation.item.input_audio_transcription.delta",
        ["item_id": item, "content_index": 0, "delta": delta], send)
    }
    do {
      guard let message = try JSONSerialization.jsonObject(with: data) as? Object else {
        throw Problem("Expected an event.")
      }
      switch message["type"] as? String {
      case "session.update":
        try configure(message)
        event("session.updated", ["session": session], send)
      case "input_audio_buffer.clear":
        reset()
        event("input_audio_buffer.cleared", [:], send)
      case "input_audio_buffer.append":
        guard let audio = message["audio"] as? String, let pcm = Data(base64Encoded: audio),
          !pcm.isEmpty, pcm.count.isMultiple(of: 2)
        else { throw Problem("Expected base64 mono PCM16 audio.") }
        guard samples + pcm.count / 2 <= 24000 * 1800 else {
          throw Problem("Commit or clear after 30 minutes.")
        }
        if stream == nil {
          let slot = try Lease()
          let (engine, code) = try catalog.load(model, language)
          stream = try RecognitionStream(recognizer: engine, language: code, format: format)
          lease = slot
        }
        guard let stream,
          let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
          let dest = buffer.int16ChannelData?[0]
        else { throw Problem("Invalid audio buffer.") }
        buffer.frameLength = buffer.frameCapacity
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: dest, count: pcm.count))
        samples += pcm.count / 2
        let partial = try stream.push(buffer)
        deltas.updateLive(partial, committed: stream.committedText, emit)
        if preview && partial != lastPreview {
          lastPreview = partial
          event("tinyasr.preview", ["item_id": item, "text": partial], send)
        }
      case "input_audio_buffer.commit":
        guard let stream else { throw Problem("Append audio before committing.") }
        defer { reset() }
        event(
          "input_audio_buffer.committed",
          ["item_id": item, "previous_item_id": previous as Any? ?? NSNull()], send)
        let final = try stream.finish()
        deltas.update(final, emit)
        event(
          "conversation.item.input_audio_transcription.completed",
          ["item_id": item, "content_index": 0, "transcript": final], send)
        previous = item
      default: throw Problem("Unsupported event.")
      }
    } catch {
      activity(ServerActivity(kind: .error, route: "/v1/realtime", status: 400))
      event("error", ["error": problem(error).body], send)
    }
  }
}

private enum APIKey {
  static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "local.guftall.tinyasr-dictation.api",
    kSecAttrAccount as String: "loopback",
  ]
  static func get(rotate: Bool = false) throws -> String {
    var read = query
    read[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(read as CFDictionary, &item)
    guard status == errSecItemNotFound || status == errSecSuccess else {
      throw Problem("Allow TinyASR to access its API key in Keychain.")
    }
    if !rotate, let data = item as? Data, let key = String(data: data, encoding: .utf8),
      key.count >= 32
    {
      return key
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw Problem("Key generation failed.")
    }
    let key = "tiny-" + bytes.map { String(format: "%02x", $0) }.joined()
    let value = [kSecValueData as String: Data(key.utf8)]
    let result =
      status == errSecSuccess
      ? SecItemUpdate(query as CFDictionary, value as CFDictionary)
      : SecItemAdd(query.merging(value) { _, v in v } as CFDictionary, nil)
    guard result == errSecSuccess else { throw Problem("Could not save the API key in Keychain.") }
    return key
  }
}

struct APIActivity: Identifiable {
  enum Kind {
    case request
    case realtimeConnected
    case realtimeDisconnected
    case error
  }

  let id = UUID()
  let timestamp: Date
  let kind: Kind
  let method: String?
  let route: String
  let status: Int?

  init(_ event: ServerActivity) {
    timestamp = Date()
    switch event.kind {
    case .request: kind = .request
    case .realtimeConnected: kind = .realtimeConnected
    case .realtimeDisconnected: kind = .realtimeDisconnected
    case .error: kind = .error
    }
    method = event.method
    route = event.route
    status = event.status
  }

  var title: String {
    switch kind {
    case .request: return "\(method ?? "Request") \(route)"
    case .realtimeConnected: return "Realtime connected"
    case .realtimeDisconnected: return "Realtime disconnected"
    case .error: return "Realtime error · \(route)"
    }
  }

  var statusLabel: String {
    if let status { return String(status) }
    switch kind {
    case .realtimeConnected: return "Connected"
    case .realtimeDisconnected: return "Disconnected"
    default: return "—"
    }
  }
}

private final class ActivityLog {
  private static let capacity = 100
  private let lock = NSLock()
  private var values = [APIActivity]()

  func append(_ value: APIActivity) -> [APIActivity] {
    lock.lock()
    values.insert(value, at: 0)
    if values.count > Self.capacity { values.removeLast(values.count - Self.capacity) }
    let result = values
    lock.unlock()
    return result
  }

  func clear() -> [APIActivity] {
    lock.lock()
    values.removeAll(keepingCapacity: true)
    let result = values
    lock.unlock()
    return result
  }
}

final class APIController: ObservableObject {
  @Published private(set) var running = false
  @Published private(set) var status = "Off"
  @Published private(set) var activity = [APIActivity]()
  @Published var port = UserDefaults.standard.object(forKey: "apiPort") as? Int ?? 17890
  var base: String { "http://127.0.0.1:\(port)/v1" }
  private var server: LocalServer?
  private var key = ""
  private var cachedKey: String?
  @Published private(set) var chatEnabled = UserDefaults.standard.bool(forKey: "chatAPIEnabled")
  private let activityLog = ActivityLog()
  private weak var library: ModelLibrary?
  var engines: () -> (Recognizer?, Recognizer?) = { (nil, nil) }
  init(_ library: ModelLibrary) { self.library = library }
  private func snapshot() -> [Entry] {
    guard let library else { return [] }
    let (first, second) = engines()
    return (library.models + library.imported).filter(library.installed).map { m in
      let a = m.name == library.selected
      let b = m.name == library.alternate
      return Entry(
        model: m, title: library.title(for: m), engine: a ? first : b ? second : nil, primary: a,
        secondary: b)
    }
  }
  func launch(secret: String) throws {
    let catalog = Catalog { [weak self] in DispatchQueue.main.sync { self?.snapshot() ?? [] } }
    let listener = LocalServer()
    let enabled = chatEnabled
    do {
      try listener.start(
        port: port, key: secret, chatEnabled: enabled, handle: { method, uri, type, body, response in
          if uri.components(separatedBy: "?")[0] == "/v1/chat/completions" ||
             uri.components(separatedBy: "?")[0] == "/v1/chat/models" {
            handleChatAPI(method, uri, type, body, response)
          } else if method == "GET" && uri.components(separatedBy: "?")[0] == "/v1/models" {
            let speech = catalog.entries().map { $0.description }
            let chat: [Object] = enabled ? DispatchQueue.main.sync {
              MainActor.assumeIsolated {
                ChatProvider.cachedModels.map { ["id":$0.slug, "object":"model", "owned_by":"openai", "name":$0.display_name] as Object }
              }
            } : []
            response.send(200, json(["object":"list", "data":speech + chat]))
          } else { route(method, uri, type, body, response, catalog) }
        },
        open: { [weak self] uri, send in
          let session = Realtime(catalog, uri, send) { [weak self] event in
            self?.record(event)
          }
          return session.receive
        },
        activity: { [weak self] event in self?.record(event) })
    } catch {
      listener.stop()
      throw Problem("Could not start the local API on port \(port). Check Keychain access or choose another port.")
    }
    server = listener
    key = secret
    cachedKey = secret
    running = true
    status = "Running on this Mac"
  }
  func setEnabled(_ enabled: Bool, rotate: Bool = false) {
    stop()
    UserDefaults.standard.set(false, forKey: "apiEnabled")
    guard enabled else { return }
    do {
      guard (1024...65535).contains(port) else {
        throw Problem("Choose a port from 1024 to 65535.")
      }
      if rotate || cachedKey == nil { cachedKey = try APIKey.get(rotate: rotate) }
      guard let cachedKey else { throw Problem("API key unavailable.") }
      try launch(secret: cachedKey)
      UserDefaults.standard.set(port, forKey: "apiPort")
      UserDefaults.standard.set(true, forKey: "apiEnabled")
    } catch { status = problem(error).message }
  }
  func stop() {
    server?.stop()
    server = nil
    running = false
    key = ""
    status = "Off"
  }
  func setChatEnabled(_ enabled: Bool) {
    let wasRunning = running
    chatEnabled = enabled
    UserDefaults.standard.set(enabled, forKey: "chatAPIEnabled")
    if wasRunning { setEnabled(true) }
  }
  func copyKey() {
    guard running else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(key, forType: .string)
    status = "API key copied"
  }
  func clearActivity() {
    let clear = { [weak self] in
      guard let self else { return }
      self.activity = self.activityLog.clear()
    }
    if Thread.isMainThread { clear() } else { DispatchQueue.main.async(execute: clear) }
  }
  private func record(_ event: ServerActivity) {
    let value = APIActivity(event)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.activity = self.activityLog.append(value)
    }
  }
}

struct APIPage: View {
  @ObservedObject var api: APIController
  @ObservedObject var library: ModelLibrary
  @State private var model = "default"
  @State private var language = ""
  @State private var languages: [String] = []
  @State private var rotate = false
  private var installed: [RemoteModel] {
    (library.models + library.imported).filter(library.installed)
  }
  private var selected: RemoteModel? {
    installed.first {
      model == "default"
        ? $0.name == library.selected
        : model == "secondary" ? $0.name == library.alternate : model == $0.apiID
    }
  }
  private var example: String {
    func quoted(_ value: String) -> String {
      "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    let lang = language.isEmpty ? "" : " --form-string language=\(quoted(language))"
    return
      "curl \(api.base)/audio/transcriptions -H \"Authorization: Bearer $TINYASR_KEY\" -F file=@speech.wav --form-string model=\(quoted(model))\(lang)"
  }
  var body: some View {
    Form {
      Section {
        Toggle("Enable local API", isOn: Binding(get: { api.running }, set: { api.setEnabled($0) }))
        HStack {
          Circle().fill(api.running ? Color.green : .secondary).frame(width: 8, height: 8)
          Text(api.status)
          Spacer()
          Text("Port")
          TextField("Port", value: $api.port, format: .number.grouping(.never)).labelsHidden()
            .frame(width: 80).disabled(api.running)
        }
        HStack {
          Text(api.base).font(.system(.body, design: .monospaced)).textSelection(.enabled)
          Spacer()
          Button("Copy key") { api.copyKey() }.disabled(!api.running)
          Button("Regenerate…") { rotate = true }.disabled(!api.running)
        }
      } footer: {
        Text(
          "Only local clients with the key can send audio. Keep the key private. Quit TinyASR to stop the server."
        )
      }
      Section("ChatGPT local API") {
        Toggle("Allow local clients to send chat to ChatGPT", isOn: Binding(
          get: { api.chatEnabled }, set: { api.setChatEnabled($0) }))
        Text("When enabled, every client with the existing API key can send chat messages to OpenAI using your ChatGPT plan. Sign in from Open ChatGPT Chat first.")
          .foregroundStyle(.secondary)
        Text("POST \(api.base)/chat/completions · GET \(api.base)/chat/models")
          .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
      }
      Section("Example request") {
        Picker("Model", selection: $model) {
          Text("Primary · default").tag("default")
          if installed.contains(where: { $0.name == library.alternate }) {
            Text("Second language · secondary").tag("secondary")
          }
          ForEach(installed) { m in Text(library.title(for: m) + " · " + m.apiID).tag(m.apiID) }
        }
        Picker("Language", selection: $language) {
          Text("Automatic").tag("")
          ForEach(languages, id: \.self) { code in
            Text((Locale.current.localizedString(forLanguageCode: code) ?? code) + " · " + code)
              .tag(code)
          }
        }
        Text(example).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        HStack {
          Text("Set TINYASR_KEY in your client and replace speech.wav.").foregroundStyle(.secondary)
          Spacer()
          Button("Copy example") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(example, forType: .string)
          }
        }
      }
      Section("Live transcription") {
        Text("ws://127.0.0.1:\(api.port)/v1/realtime").textSelection(.enabled)
        Text(
          "Send 24 kHz mono PCM16 audio and commit each turn. The client controls the microphone. Model and language are set per request, independently of Dictation."
        ).foregroundStyle(.secondary)
      }
      Section("Recent activity") {
        HStack {
          Text("Requests and realtime connections stay in memory on this Mac.")
            .foregroundStyle(.secondary)
          Spacer()
          Button("Clear") { api.clearActivity() }.disabled(api.activity.isEmpty)
        }
        if api.activity.isEmpty {
          Text("No activity yet.").foregroundStyle(.secondary)
        } else {
          ForEach(api.activity) { event in
            HStack(alignment: .top, spacing: 10) {
              VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.system(.body, design: .monospaced))
                Text(event.timestamp, style: .time).foregroundStyle(.secondary)
              }
              Spacer()
              Text(event.statusLabel).foregroundStyle(.secondary)
            }
          }
        }
      }
    }.formStyle(.grouped)
      .confirmationDialog(
        "Replace the API key and disconnect current clients?", isPresented: $rotate
      ) {
        Button("Regenerate key", role: .destructive) { api.setEnabled(true, rotate: true) }
      }
      .task(id: selected?.name) {
        language = ""
        languages = []
        guard let name = selected?.name else { return }
        if name == library.selected {
          languages = library.languages
        } else if name == library.alternate && !library.alternateLanguages.isEmpty {
          languages = library.alternateLanguages
        } else {
          let codes = await Task.detached(priority: .utility) {
            (try? Recognizer(path: ModelLibrary.path(for: name)).languages) ?? []
          }.value
          if !Task.isCancelled { languages = codes }
        }
      }
  }
}
