import AppKit
import SwiftUI

struct SavedDictation: Identifiable, Codable {
    let id: UUID
    let date: Date
    let text: String
    let language: String
    let app: String
}

struct DictionaryRule: Identifiable, Codable {
    let id: UUID
    let heard: String
    let replacement: String
}

struct DictionaryMatcher {
    private let pattern: NSRegularExpression?
    private let replacements: [String: String]

    init(_ rules: [DictionaryRule]) {
        replacements = Dictionary(rules.map { ($0.heard.lowercased(), $0.replacement) }, uniquingKeysWith: { _, last in last })
        let phrases = rules.map(\.heard).sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
        let word = #"[\p{L}\p{M}\p{N}_\x{200C}]"#
        pattern = phrases.isEmpty ? nil : try? NSRegularExpression(
            pattern: "(?<!\(word))(?:\(phrases.joined(separator: "|")))(?!\(word))", options: .caseInsensitive)
    }

    func apply(_ text: String) -> String {
        guard let pattern else { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            if let value = replacements[source.substring(with: match.range).lowercased()] {
                result.replaceCharacters(in: match.range, with: value)
            }
        }
        return result as String
    }
}

final class DictationTools: ObservableObject {
    private let defaults: UserDefaults
    private let file: URL
    private var cleanup: Timer?
    @Published private(set) var history: [SavedDictation] = []
    @Published var error: String?
    @Published var retention: Int {
        didSet { defaults.set(retention, forKey: "historyDays"); prune() }
    }
    @Published var rules: [DictionaryRule] {
        didSet { defaults.set(try? JSONEncoder().encode(rules), forKey: "dictionaryRules") }
    }

    init(defaults: UserDefaults = .standard, directory: URL = ModelLibrary.directory.deletingLastPathComponent()) {
        self.defaults = defaults
        file = directory.appendingPathComponent("history.json")
        retention = defaults.integer(forKey: "historyDays")
        rules = (try? JSONDecoder().decode([DictionaryRule].self, from: defaults.data(forKey: "dictionaryRules") ?? Data())) ?? []
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                history = try JSONDecoder().decode([SavedDictation].self, from: Data(contentsOf: file))
                prune()
            } catch { self.error = "Unable to read local history. \(error.localizedDescription)" }
        }
        cleanup = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.prune() }
    }
    deinit { cleanup?.invalidate() }

    func save(_ text: String, language: String, app: String, now: Date = Date()) {
        guard retention > 0, !text.isEmpty else { return }
        history.insert(SavedDictation(id: UUID(), date: now, text: text, language: language, app: app), at: 0)
        prune(now: now)
        persist()
    }
    func prune(now: Date = Date()) {
        let count = history.count
        let cutoff = now.addingTimeInterval(-Double(retention) * 86400)
        history.removeAll { retention <= 0 || $0.date <= cutoff }
        if history.count != count { persist() }
    }
    func remove(_ id: UUID? = nil) {
        history.removeAll { id == nil || $0.id == id }
        persist()
    }
    private func persist() {
        do {
            if history.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            } else {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(history).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            error = nil
        } catch { self.error = "History could not be updated. \(error.localizedDescription)" }
    }
}

struct HistoryPage: View {
    @ObservedObject var tools: DictationTools
    @State private var query = ""
    @State private var confirm = false
    @State private var disable = false
    @State private var copied: UUID?
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Keep transcripts", selection: Binding(get: { tools.retention }, set: { days in
                    if days == 0 && !tools.history.isEmpty { disable = true }
                    else { tools.retention = days }
                })) {
                    Text("Off").tag(0)
                    Text("24 hours").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                }.frame(width: 240)
                Spacer()
                Button("Clear history", role: .destructive) { confirm = true }.disabled(tools.history.isEmpty)
            }
            Text("Only completed external dictations are saved. Turning history off deletes saved transcripts. Audio is never stored.")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            if let error = tools.error { Text(error).foregroundStyle(.red) }
            TextField("Search transcripts", text: $query).textFieldStyle(.roundedBorder)
            List(tools.history.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(entry.app).bold()
                        Text(entry.language.isEmpty ? "Auto" : entry.language.uppercased())
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Button(copied == entry.id ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.text, forType: .string)
                            copied = entry.id
                        }
                        Button { tools.remove(entry.id) } label: { Image(systemName: "trash") }.help("Delete transcript")
                    }.font(.caption).foregroundStyle(.secondary).buttonStyle(.borderless)
                    Text(entry.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 7)
            }.overlay {
                if tools.history.isEmpty {
                    ContentUnavailableView(tools.retention == 0 ? "History is off" : "No dictations yet", systemImage: "clock")
                }
            }
        }.padding(20).onAppear { tools.prune() }
        .confirmationDialog("Turn off history and delete all saved transcripts?", isPresented: $disable) {
            Button("Turn off and delete", role: .destructive) { tools.retention = 0 }
        }
        .confirmationDialog("Delete all saved transcripts?", isPresented: $confirm) {
            Button("Delete all", role: .destructive) { tools.remove() }
        }
    }
}

struct DictionaryPage: View {
    @ObservedObject var tools: DictationTools
    @State private var heard = ""
    @State private var preferred = ""
    @State private var editing: UUID?
    private var key: String { heard.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var value: String { preferred.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func reset() { heard = ""; preferred = ""; editing = nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Replace whole words or phrases as you dictate. For example, “tiny asr” → “TinyASR” or “می خواهم” → “می‌خواهم”. Changes apply to the next recording.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("Recognized phrase", text: $heard)
                Image(systemName: "arrow.right")
                TextField("Preferred spelling", text: $preferred)
                if editing != nil { Button("Cancel") { reset() } }
                Button(editing == nil ? "Add" : "Save") {
                    let rule = DictionaryRule(id: editing ?? UUID(), heard: key, replacement: value)
                    if let index = tools.rules.firstIndex(where: { $0.id == editing }) { tools.rules[index] = rule }
                    else { tools.rules.append(rule) }
                    reset()
                }.buttonStyle(.borderedProminent).disabled(key.isEmpty || value.isEmpty ||
                    tools.rules.contains { $0.id != editing && $0.heard.lowercased() == key.lowercased() })
            }.textFieldStyle(.roundedBorder)
            List(tools.rules) { rule in
                HStack {
                    Text(rule.heard).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Text(rule.replacement).bold()
                    Spacer()
                    Button("Edit") { editing = rule.id; heard = rule.heard; preferred = rule.replacement }
                    Button {
                        tools.rules.removeAll { $0.id == rule.id }
                        if editing == rule.id { reset() }
                    } label: { Image(systemName: "trash") }.help("Remove rule")
                }.buttonStyle(.borderless).padding(.vertical, 6)
            }.overlay { if tools.rules.isEmpty { ContentUnavailableView("No custom spellings", systemImage: "book") } }
        }.padding(20)
    }
}

private struct RecordingActions: View {
    @ObservedObject var controls: RecordingControls
    var body: some View {
        VStack(spacing: 8) {
            if controls.recovering {
                Label("Transcript available", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(controls.message).font(.caption).multilineTextAlignment(.center).lineLimit(2)
                HStack {
                    Button("Copy") { controls.copy?() }
                    if controls.canRetry { Button("Retry insertion") { controls.retry?() } }
                    Button("Dismiss") { controls.dismiss?() }
                }
            } else {
                HStack {
                    if let icon = controls.icon { Image(nsImage: icon).resizable().frame(width: 20, height: 20) }
                    Text(controls.destination).lineLimit(1)
                    Text(controls.language).foregroundStyle(.secondary)
                    Spacer()
                    if controls.locked { Image(systemName: "lock.fill").foregroundStyle(.purple) }
                    if controls.warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(controls.duration).monospacedDigit()
                }
                HStack {
                    Button { controls.pause?() } label: { Label(controls.paused ? "Resume" : "Pause", systemImage: controls.paused ? "play.fill" : "pause.fill") }
                    Button { controls.finish?() } label: { Label("Finish", systemImage: "checkmark") }.buttonStyle(.borderedProminent)
                    Button("Cancel", role: .destructive) { controls.cancel?() }
                }
            }
        }.padding(.horizontal, 18).frame(width: 336, height: controls.recovering ? 116 : 88)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 19))
            .environment(\.colorScheme, .dark)
    }
}

final class RecordingControls: ObservableObject {
    @Published var locked = false
    @Published var paused = false
    @Published var warning = false
    @Published var duration = "0:00"
    @Published var message = ""
    var destination = ""
    var language = ""
    var icon: NSImage?
    var recovering = false
    var pause: (() -> Void)?
    var finish: (() -> Void)?
    var cancel: (() -> Void)?
    var copy: (() -> Void)?
    var retry: (() -> Void)?
    private var panel: NSPanel?
    var visible: Bool { panel?.isVisible == true }
    var containsMouse: Bool { visible && panel?.frame.contains(NSEvent.mouseLocation) == true }
    var dismiss: (() -> Void)?
    private var timer: Timer?
    private var keepOpenUntil: TimeInterval = 0
    private var started: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start(app: NSRunningApplication?, language: String) {
        hide()
        recovering = false
        destination = app?.localizedName ?? "Dictation"
        icon = app?.icon
        self.language = language.isEmpty ? "Auto" : language.uppercased()
        warning = false
        paused = false
        duration = "0:00"
        started = now
        keepOpenUntil = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        guard let screen = screen else { return }
        let seconds = Int(now - started)
        let clock = String(format: "%d:%02d", seconds / 60, seconds % 60)
        if duration != clock { duration = clock }
        let mouse = NSEvent.mouseLocation
        let band = NSRect(x: screen.frame.midX - 185, y: screen.frame.maxY - 44, width: 370, height: 44)
        if band.contains(mouse) || (panel?.isVisible == true && panel?.frame.insetBy(dx: -8, dy: -12).contains(mouse) == true) {
            keepOpenUntil = now + 0.45
        }
        if paused || now < keepOpenUntil { show() }
        else if visible { panel?.orderOut(nil) }
    }
    func warn() {
        warning = true
        keepOpenUntil = now + 3
    }
    private(set) var canRetry = true
    func recover(_ reason: String, canRetry: Bool = true) {
        self.canRetry = canRetry
        hide()
        recovering = true
        message = reason
        show()
    }
    private var screen: NSScreen? { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main }
    private func show() {
        if let panel { if !panel.isVisible { panel.orderFrontRegardless() }; return }
        guard let screen else { return }
        let height: CGFloat = recovering ? 116 : 88
        let top = screen.frame.maxY - max(28, screen.safeAreaInsets.top) - 7
        let rect = NSRect(x: screen.frame.midX - 168, y: top - height, width: 336, height: height)
        let window = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        window.contentView = NSHostingView(rootView: RecordingActions(controls: self))
        window.orderFrontRegardless()
        panel = window
    }
    func hide() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        recovering = false
    }
}
