import AppKit
import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
import AVFoundation
import ApplicationServices

struct RemoteModel: Codable, Identifiable {
    let name: String
    let sha: String
    let size: Int
    var id: String { name }
    var isImported: Bool { name.hasPrefix("Imported/") }
    var filename: String { (name as NSString).lastPathComponent }
    var code: String { isImported ? String(filename.dropLast(4)) : String(name.dropLast(7)) }
    var title: String {
        if isImported { return code }
        return code.split(separator: "-").map { Locale.current.localizedString(forLanguageCode: String($0)) ?? String($0).uppercased() }.joined(separator: " · ")
    }
}
struct ModelManifest: Codable {
    var revisions: [String: String] = [:]
    var installedAt: [String: Date] = [:]
}
struct GitTree: Decodable {
    struct Entry: Decodable { let path: String; let type: String; let sha: String; let size: Int? }
    let sha: String
    let tree: [Entry]
    let truncated: Bool
}

final class ModelLibrary: ObservableObject {
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TinyASR Dictation/models", isDirectory: true)
    static var selectedName: String { UserDefaults.standard.string(forKey: "selectedModel") ?? "en-ru-uk.tzf.gz" }
    static func path(for name: String) -> URL { directory.appendingPathComponent(name.hasSuffix(".gz") ? String(name.dropLast(3)) : name) }
    static var selectedPath: URL {
        let local = path(for: selectedName)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        return Bundle.main.resourceURL!.appendingPathComponent("models/en-ru-uk.tzf")
    }
    lazy var api = APIController(self)
    lazy var tools = DictationTools()
    @Published var alternate = UserDefaults.standard.string(forKey: "alternateModel") ?? "en-fa.tzf.gz" {
        didSet {
            UserDefaults.standard.set(alternate, forKey: "alternateModel")
            onAlternate?()
        }
    }
    @Published var alternateLanguages: [String] = []
    @Published var alternateStatus = ""
    @Published var alternateLanguage = UserDefaults.standard.string(forKey: "alternateLanguage") ?? "fa" {
        didSet { UserDefaults.standard.set(alternateLanguage, forKey: "alternateLanguage") }
    }
    var onAlternate: (() -> Void)?
    @Published var activeTestModel = ""
    @Published var activeTestLanguage = ""
    @Published var testing = false
    @Published var testTranscript = ""
    weak var composer: NSTextView?
    private var draft = ""
    private var selection = NSRange()
    private var lastPartial = ""
    func beginTestDraft() {
        draft = testTranscript
        selection = composer?.selectedRange() ?? NSRange(location: draft.utf16.count, length: 0)
        lastPartial = ""
        composer?.window?.makeFirstResponder(composer)
    }
    func applyTestText(_ text: String) {
        guard text != lastPartial else { return }
        lastPartial = text
        testTranscript = text.isEmpty ? draft : (draft as NSString).replacingCharacters(in: selection, with: text)
        composer?.string = testTranscript
        let caret = text.isEmpty ? selection : NSRange(location: selection.location + text.utf16.count, length: 0)
        composer?.setSelectedRange(caret)
        composer?.scrollRangeToVisible(caret)
    }
    var testPageVisible = false
    var startTest: (() -> Void)?
    var stopTest: (() -> Void)?
    private let preferences: UserDefaults
    @Published var showMenuBarItem: Bool {
        didSet { preferences.set(showMenuBarItem, forKey: "showMenuBarItem") }
    }
    @Published private var customTitles: [String: String]
    func title(for model: RemoteModel) -> String { customTitles[model.name] ?? model.title }
    var selectedTitle: String {
        customTitles[selected] ?? (imported + models).first { $0.name == selected }?.title ?? selected
    }
    func rename(_ model: RemoteModel, to title: String) {
        guard model.isImported else { return }
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        customTitles[model.name] = value.isEmpty || value == model.title ? nil : value
        preferences.set(customTitles, forKey: "modelDisplayTitles")
    }
    func visibleModels(search: String) -> [RemoteModel] {
        let matches = (imported + models).filter { search.isEmpty || title(for: $0).localizedCaseInsensitiveContains(search) || $0.title.localizedCaseInsensitiveContains(search) || $0.name.localizedCaseInsensitiveContains(search) }
        let groups = Dictionary(grouping: matches, by: installed)
        return groups[true, default: []] + groups[false, default: []]
    }
    @Published private(set) var imported: [RemoteModel] = []
    @Published var models: [RemoteModel] = []
    @Published var selected = ModelLibrary.selectedName
    @Published var checking = false
    @Published var busyModel: String?
    @Published private(set) var transfer: (received: Int64, total: Int64)?
    private var downloadTask: Task<Void, Never>?
    private var transferID: UUID?
    func cancelDownload() {
        guard transfer != nil else { return }
        downloadTask?.cancel()
        transfer = nil
        activity = "Cancelling…"
    }
    @Published var activity = ""
    @Published var error: String?
    @Published var lastChecked: Date?
    @Published var runtimeStatus = "Loading recognition engine…"
    @Published var engineBusy = true
    @Published var languages: [String] = []
    @Published private var modelLanguages: [String: String]
    var language: String {
        get {
            guard let code = modelLanguages[selected], languages.contains(code) else { return "" }
            return code
        }
        set {
            guard newValue.isEmpty || languages.contains(newValue) else { return }
            modelLanguages[selected] = newValue.isEmpty ? nil : newValue
            preferences.set(modelLanguages, forKey: "modelLanguages")
        }
    }
    @Published var accessibility = AXIsProcessTrusted()
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    var onSelect: ((String, @escaping (Result<[String], Error>) -> Void) -> Void)?
    private var manifest = ModelManifest()
    private var revision = ""
    private var timer: Timer?
    private let manifestURL = directory.appendingPathComponent("installed.json")
    private let catalogURL = directory.appendingPathComponent("catalog.json")
    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        showMenuBarItem = preferences.object(forKey: "showMenuBarItem") as? Bool ?? true
        if let saved = preferences.dictionary(forKey: "modelLanguages") as? [String: String] {
            modelLanguages = saved
        } else {
            let previous = preferences.string(forKey: "language") ?? ""
            let migrated = previous.isEmpty ? [:] : [Self.selectedName: previous]
            modelLanguages = migrated
            preferences.set(migrated, forKey: "modelLanguages")
        }
        let savedTitles = preferences.dictionary(forKey: "modelDisplayTitles") as? [String: String] ?? [:]
        customTitles = savedTitles.filter { $0.key.hasPrefix("Imported/") }
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: Self.imports, withIntermediateDirectories: true)
            imported = try Self.importedModels(in: Self.imports)
            if let data = try? Data(contentsOf: manifestURL) { manifest = try JSONDecoder().decode(ModelManifest.self, from: data) }
            if let data = try? Data(contentsOf: catalogURL) { models = try JSONDecoder().decode([RemoteModel].self, from: data) }
            revision = UserDefaults.standard.string(forKey: "catalogRevision") ?? ""
            let existing = Self.path(for: "en-ru-uk.tzf.gz")
            if !FileManager.default.fileExists(atPath: existing.path) {
                try FileManager.default.copyItem(at: Bundle.main.resourceURL!.appendingPathComponent("models/en-ru-uk.tzf"), to: existing)
                manifest.revisions["en-ru-uk.tzf.gz"] = "b3c9fc7d8f0270eaeae847dfb85d43e81450308f"
                try save()
            }
        } catch { self.error = error.localizedDescription }
        if models.isEmpty { models = [RemoteModel(name: "en-ru-uk.tzf.gz", sha: "", size: 33400935)] }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.accessibility = AXIsProcessTrusted()
            self?.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }
    deinit { timer?.invalidate() }
    private func save() throws { try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic) }
    func installed(_ model: RemoteModel) -> Bool { FileManager.default.fileExists(atPath: Self.path(for: model.name).path) }
    func updateAvailable(_ model: RemoteModel) -> Bool {
        installed(model) && !model.sha.isEmpty && manifest.revisions[model.name] != model.sha
    }
    func installedDate(_ model: RemoteModel) -> Date? { manifest.installedAt[model.name] }
    func check() {
        guard !checking, busyModel == nil else { return }
        checking = true
        error = nil
        Task { @MainActor in
            defer { checking = false }
            do {
                var request = URLRequest(url: URL(string: "https://api.github.com/repos/dkaraush/tinyasr/git/trees/main?recursive=1")!)
                request.setValue("TinyASR-Dictation", forHTTPHeaderField: "User-Agent")
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.timeoutInterval = 30
                let (data, response) = try await URLSession.shared.data(for: request)
                try Self.validate(response)
                let tree = try JSONDecoder().decode(GitTree.self, from: data)
                guard !tree.truncated else { throw DictationError.message("GitHub returned an incomplete model list. Try again later.") }
                let catalog = tree.tree.compactMap { entry -> RemoteModel? in
                    let parts = entry.path.split(separator: "/")
                    guard parts.count == 2, parts[0] == "models", entry.type == "blob", parts[1].hasSuffix(".tzf.gz"),
                          let size = entry.size, size > 0 else { return nil }
                    return RemoteModel(name: String(parts[1]), sha: entry.sha, size: size)
                }.sorted { $0.title < $1.title }
                guard !catalog.isEmpty else { throw DictationError.message("No TinyASR models were found in the repository.") }
                revision = tree.sha
                UserDefaults.standard.set(tree.sha, forKey: "catalogRevision")
                models = catalog
                lastChecked = Date()
                try JSONEncoder().encode(catalog).write(to: catalogURL, options: .atomic)
            } catch { self.error = error.localizedDescription }
        }
    }
    static var imports: URL { directory.appendingPathComponent("Imported", isDirectory: true) }

    static func importedModels(in folder: URL) throws -> [RemoteModel] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: .skipsHiddenFiles)
        return try files.filter { $0.pathExtension == "tzf" }.compactMap { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize else { return nil }
            return RemoteModel(name: "Imported/" + url.lastPathComponent, sha: "", size: size)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func copyModel(_ source: URL, into folder: URL) throws {
        let fm = FileManager.default
        let file = source.resolvingSymlinksInPath()
        let compressed = file.lastPathComponent.lowercased().hasSuffix(".tzf.gz")
        let raw = compressed ? file.deletingPathExtension() : file
        guard raw.pathExtension.lowercased() == "tzf",
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw DictationError.message("Choose a TinyASR .tzf or .tzf.gz file.")
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: staging) }
        if compressed {
            try unpack(file, to: staging)
        } else {
            try fm.copyItem(at: file, to: staging)
        }
        let validator = Process()
        validator.executableURL = Bundle.main.executableURL!
        validator.arguments = ["--validate-model", staging.path]
        validator.standardError = FileHandle.nullDevice
        try validator.run()
        validator.waitUntilExit()
        guard validator.terminationStatus == 0 else {
            throw DictationError.message("TinyASR could not load this file. Choose a compatible .tzf model.")
        }
        let base = String(raw.deletingPathExtension().lastPathComponent.drop(while: { $0 == "." }))
        guard !base.isEmpty else { throw DictationError.message("Choose a model with a filename.") }
        var index = 1
        while true {
            let suffix = index == 1 ? "" : " (\(index))"
            let destination = folder.appendingPathComponent(base + suffix + ".tzf")
            if !fm.fileExists(atPath: destination.path) {
                try fm.moveItem(at: staging, to: destination)
                return
            }
            if fm.contentsEqual(atPath: staging.path, andPath: destination.path) { return }
            index += 1
        }
    }

    func importModels(_ urls: [URL]) {
        guard busyModel == nil, !engineBusy else { return }
        busyModel = "Imported/"
        error = nil
        Task { @MainActor in
            defer { busyModel = nil }
            do {
                let (copies, failures) = try await Task.detached(priority: .userInitiated) {
                    var failures: [String] = []
                    for url in urls {
                        do { try Self.copyModel(url, into: Self.imports) }
                        catch { failures.append("\(url.lastPathComponent) — \(error.localizedDescription)") }
                    }
                    return (try Self.importedModels(in: Self.imports), failures)
                }.value
                imported = copies
                if !failures.isEmpty { error = failures.joined(separator: "\n") }
            } catch { self.error = error.localizedDescription }
        }
    }

    private static func unpack(_ source: URL, to staging: URL) throws {
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw DictationError.message("Could not create a temporary model file.")
        }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-dc", source.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DictationError.message("Could not unpack this model. Your installed model was kept.") }
        try output.synchronize()
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw DictationError.message(status == 403 || status == 429 ? "GitHub's request limit was reached. Try again later." : "Download failed with HTTP status \(status).")
        }
    }
    func select(_ model: RemoteModel) {
        guard busyModel == nil, !engineBusy else { return }
        if !installed(model) {
            if model.isImported { error = "This copy is missing. Import the model again." }
            else { download(model) }
            return
        }
        busyModel = model.name
        activity = "Loading \(self.title(for: model))…"
        activate(model)
    }
    private func activate(_ model: RemoteModel) {
        guard let onSelect else { error = "The recognition engine is not ready."; busyModel = nil; return }
        onSelect(model.name) { result in
            switch result {
            case .success(let languages):
                self.selected = model.name
                self.languages = languages
            case .failure(let error): self.error = error.localizedDescription
            }
            self.busyModel = nil
            self.activity = ""
        }
    }
    func download(_ model: RemoteModel) {
        guard busyModel == nil, !engineBusy, !checking else { return }
        guard !revision.isEmpty else { check(); return }
        busyModel = model.name
        activity = "Downloading \(self.title(for: model))…"
        error = nil
        let commit = revision
        let id = UUID()
        transferID = id
        transfer = (0, Int64(model.size))
        downloadTask = Task { @MainActor [self] in
            defer { downloadTask = nil; transferID = nil; transfer = nil }
            do {
                _ = try await Self.fetch(model, revision: commit, progress: { [weak self] bytes in
                    DispatchQueue.main.async {
                        guard let self, self.transferID == id, let current = self.transfer,
                              bytes > current.received else { return }
                        self.transfer = (min(bytes, current.total), current.total)
                    }
                }, beforeInstall: {
                    try Task.checkCancellation()
                    self.transfer = nil
                    self.activity = "Verifying and unpacking…"
                })
                var updated = self.manifest
                updated.revisions[model.name] = model.sha
                updated.installedAt[model.name] = Date()
                try JSONEncoder().encode(updated).write(to: self.manifestURL, options: .atomic)
                self.manifest = updated
                // Download and update both end by selecting the validated model.
                self.activity = "Loading \(self.title(for: model))…"
                self.activate(model)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
                self.busyModel = nil
                self.activity = ""
            }
        }
    }
    static func fetch(_ model: RemoteModel, revision: String,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in },
                      beforeInstall: @MainActor () throws -> Void = {}) async throws -> URL {
        guard model.name.range(of: #"^[a-z0-9-]+\.tzf\.gz$"#, options: .regularExpression) != nil,
              revision.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil else {
            throw DictationError.message("The model catalog contains an invalid filename or revision.")
        }
        let url = URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(revision)/models/\(model.name)")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let monitor = Task {
            while !Task.isCancelled {
                if let task = await session.allTasks.first {
                    progress(task.countOfBytesReceived)
                }
                try await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        defer { monitor.cancel() }
        let (temporary, response) = try await session.download(for: request)
        monitor.cancel()
        defer { try? FileManager.default.removeItem(at: temporary) }
        try validate(response)
        try await beforeInstall()
        try Task.checkCancellation()
        let compressed = try Data(contentsOf: temporary)
        guard compressed.count == model.size else { throw DictationError.message("The model download is incomplete. Your installed model was kept.") }
        var blob = Data("blob \(compressed.count)\0".utf8)
        blob.append(compressed)
        let sha = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        guard sha == model.sha else { throw DictationError.message("Model verification failed. Your installed model was kept.") }
        let staging = directory.appendingPathComponent(".\(UUID().uuidString).tzf")
        defer { try? FileManager.default.removeItem(at: staging) }
        try unpack(temporary, to: staging)
        // New formats must load successfully before replacing a working model.
        _ = try Recognizer(path: staging)
        let destination = path(for: model.name)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else { try FileManager.default.moveItem(at: staging, to: destination) }
        return destination
    }
}

private struct TestComposer: NSViewRepresentable {
    let library: ModelLibrary

    final class Coordinator: NSObject, NSTextViewDelegate {
        let library: ModelLibrary
        init(_ library: ModelLibrary) { self.library = library }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            library.testTranscript = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(library) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        editor.isRichText = false
        editor.font = .systemFont(ofSize: 17)
        editor.textContainerInset = NSSize(width: 14, height: 16)
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.setAccessibilityLabel("Test composer")
        editor.string = library.testTranscript
        editor.delegate = context.coordinator
        library.composer = editor
        DispatchQueue.main.async { editor.window?.makeFirstResponder(editor) }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isEditable = !library.testing
        if editor.string != library.testTranscript { editor.string = library.testTranscript }
    }
}

struct LibraryWindow: View {
    @ObservedObject var library: ModelLibrary
    @ObservedObject private var keys = DictationKeys.shared
    @State private var section = "Models"
    @State private var search = ""
    @State private var renaming: RemoteModel?
    @State private var newTitle = ""
    @AppStorage("beamWidth") private var beam = 4
    @AppStorage(TranscriptMode.key) private var transcriptMode = TranscriptMode.away
    @AppStorage(RecordingIndicator.preferenceKey) private var showRecordingWaveform = true
    @AppStorage("mouseForwardAsFn") private var mouseForwardAsFn = false
    @AppStorage("dictationMouseButton") private var mouseButton = 4
    @AppStorage("holdDelay") private var holdDelay = 0.15
    @AppStorage("recordingLimit") private var recordingLimit = 600.0
    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 40, height: 40).accessibilityHidden(true)
                    Text("TinyASR").font(.title2.bold())
                }.padding(.top, 18)
                VStack(spacing: 5) {
                    navigation("Models", icon: "square.stack.3d.up")
                    navigation("Test", icon: "mic")
                    navigation("Dictation", icon: "waveform.badge.mic")
                    navigation("Dictionary", icon: "book")
                    navigation("History", icon: "clock")
                    navigation("Developer API", icon: "chevron.left.forwardslash.chevron.right")
                    navigation("Permissions", icon: "lock.shield")
                }
                Spacer()
                VStack(alignment: .leading, spacing: 7) {
                    Label("On-device recognition", systemImage: "desktopcomputer").font(.caption.weight(.medium))
                    Text("Your voice stays on this Mac.").font(.caption).foregroundStyle(.secondary)
                }.padding(.bottom, 18)
            }.padding(.horizontal, 18).frame(minWidth: 190)
            .navigationSplitViewColumnWidth(220)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(section == "Models" ? "Model library" : section).font(.system(size: 28, weight: .bold))
                        Text(subtitle).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if section == "Models" {
                        Button {
                            let panel = NSOpenPanel()
                            panel.title = "Import a TinyASR model"
                            panel.message = "Choose .tzf or .tzf.gz files. TinyASR keeps its own copies."
                            panel.prompt = "Import"
                            panel.allowsMultipleSelection = true
                            panel.allowedContentTypes = [UTType(filenameExtension: "tzf") ?? .data, .gzip]
                            panel.begin { response in
                                guard response == .OK, !panel.urls.isEmpty else { return }
                                search = ""
                                library.importModels(panel.urls)
                            }
                        } label: {
                            Label(library.busyModel == "Imported/" ? "Importing…" : "Import…", systemImage: "square.and.arrow.down")
                        }
                        .disabled(library.engineBusy || library.busyModel != nil)
                        .accessibilityIdentifier("import-model")
                        Button { library.check() } label: { Label(library.checking ? "Checking…" : "Check for updates", systemImage: "arrow.clockwise") }
                            .disabled(library.checking || library.busyModel != nil)
                            .accessibilityIdentifier("check-model-updates")
                    }
                }.padding(28)
                Divider()
                if let error = library.error {
                    HStack { Image(systemName: "exclamationmark.triangle"); Text(error); Spacer(); Button("Dismiss") { library.error = nil } }
                        .padding(14).background(.orange.opacity(0.12)).padding([.horizontal, .top], 20)
                }
                if let transfer = library.transfer {
                    let fraction = Double(transfer.received) / Double(max(1, transfer.total))
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(library.activity).lineLimit(1)
                                Spacer()
                                Text("\(transfer.received.formatted(.byteCount(style: .file))) of \(transfer.total.formatted(.byteCount(style: .file))) · \(Int(fraction * 100))%")
                                    .monospacedDigit()
                            }.font(.caption)
                            ProgressView(value: fraction)
                        }
                        Button("Cancel") { library.cancelDownload() }
                    }.padding(.horizontal, 20).padding(.top, 12)
                }
                if section == "Models" { models }
                else if section == "Test" { testPage }
                else if section == "Dictation" { dictation }
                else if section == "History" { HistoryPage(tools: library.tools) }
                else if section == "Dictionary" { DictionaryPage(tools: library.tools) }
                else if section == "Developer API" { APIPage(api: library.api, library: library) }
                else { permissions }
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(library.engineBusy ? .orange : .green).frame(width: 7, height: 7)
                    Text(library.runtimeStatus).lineLimit(1)
                    Spacer()
                    if section != "Test" { Text("Hold \(keys.name(.talk)) to speak").foregroundStyle(.secondary) }
                }.font(.caption).padding(14)
            }.background(Color(nsColor: .windowBackgroundColor))
        }.frame(minWidth: 860, minHeight: 580)
        .task { library.check() }
        .sheet(item: $renaming) { model in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename model").font(.title2.bold())
                Text(model.filename).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                TextField("Model title", text: $newTitle).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Use default") { newTitle = model.title }
                    Spacer()
                    Button("Cancel") { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        library.rename(model, to: newTitle)
                        renaming = nil
                        search = ""
                    }.keyboardShortcut(.defaultAction)
                        .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24).frame(width: 420)
        }
    }
    private var subtitle: String {
        switch section {
        case "Developer API": return "Transcribe files and live audio from other apps on this Mac."
        case "History": return "Find and copy recent dictations stored on this Mac."
        case "Dictionary": return "Set preferred spellings for names, phrases and technical terms."
        case "Models": return "Choose the languages you speak. Download once, dictate offline."
        case "Test": return "Hold \(keys.name(.talk)) or press \(keys.name(.talk)) + \(keys.name(.lock)) for hands-free dictation. Press any key to finish."
        case "Dictation": return "Fine-tune recognition and the hold-to-talk shortcut."
        default: return "Allow microphone recording and text insertion into your apps."
        }
    }
    private func navigation(_ name: String, icon: String) -> some View {
        Button { section = name } label: {
            Label(name, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(section == name ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
    }
    private var models: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search languages or model name", text: $search).textFieldStyle(.plain)
            }.padding(11).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            if let checked = library.lastChecked {
                Text("Checked \(checked.formatted(date: .abbreviated, time: .shortened)) · \(library.models.count + library.imported.count) models")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(library.visibleModels(search: search)) { model in
                        modelCard(model)
                    }
                }.padding(.bottom, 8)
            }.id(library.imported.map(\.id))
        }.padding(22)
    }
    private func modelCard(_ model: RemoteModel) -> some View {
        let active = library.selected == model.name
        let downloaded = library.installed(model)
        let update = library.updateAvailable(model)
        let busy = library.busyModel == model.name
        return HStack(spacing: 16) {
            Image(systemName: active ? "waveform.circle.fill" : "waveform.circle")
                .font(.system(size: 34)).foregroundStyle(active ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text(library.title(for: model)).help(library.title(for: model)).font(.headline).lineLimit(1).truncationMode(.middle); if active { Text("Selected").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor) } }
                Text(model.filename).lineLimit(1).truncationMode(.middle).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(model.size), countStyle: .file) + (model.isImported ? "" : " download"))
                    if model.isImported { Label("Imported", systemImage: "folder") }
                    else if downloaded { Label("On this Mac", systemImage: "checkmark.circle") }
                    if update { Text("Update available").foregroundStyle(.orange) }
                }.font(.caption).foregroundStyle(.secondary)
                if busy { Text(library.activity).font(.caption).foregroundStyle(Color.accentColor) }
            }
            Spacer(minLength: 10)
            if busy { ProgressView().controlSize(.small) }
            else {
                if model.isImported {
                    Button {
                        newTitle = library.title(for: model)
                        renaming = model
                    } label: { Label("Rename", systemImage: "pencil").labelStyle(.iconOnly) }
                        .help("Rename model")
                }
                if update {
                    Button("Update") { library.download(model) }.accessibilityIdentifier("update-\(model.code)")
                }
                if !active || !downloaded {
                    Button(downloaded || model.isImported ? "Select" : "Download & select") { library.select(model) }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("select-\(model.code)")
                } else { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).padding(8) }
            }
        }.padding(18).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(active ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.07), lineWidth: 1))
            .disabled(library.busyModel != nil || library.engineBusy || (library.checking && !downloaded))
    }
    private var testPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(library.testing ? library.activeTestModel : library.selectedTitle, systemImage: "waveform").lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(library.testing ? library.activeTestLanguage : (library.language.isEmpty ? "Automatic" : library.language.uppercased()))
                Text(beam == 1 ? "Greedy" : "Beam \(beam)")
            }.font(.callout).foregroundStyle(.secondary)
            TestComposer(library: library)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(library.testing ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1))
            HStack {
                if library.testing {
                    Button { library.stopTest?() } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Button { library.startTest?() } label: { Label("Start test", systemImage: "mic.fill") }
                        .buttonStyle(.borderedProminent)
                        .disabled(library.engineBusy || library.busyModel != nil || !library.microphone)
                }
                if !library.microphone { Text("Enable microphone access in Permissions.").font(.caption) }
                Spacer()
                Button("Clear") { library.testTranscript = "" }.disabled(library.testing || library.testTranscript.isEmpty)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(library.testTranscript, forType: .string)
                }.disabled(library.testTranscript.isEmpty)
            }.controlSize(.large)
        }.padding(22)
        .onAppear { library.testPageVisible = true }
        .onDisappear { library.testPageVisible = false; library.stopTest?() }
    }
    private var dictation: some View {
        Form {
            Section("Recognition") {
                Picker("Language", selection: $library.language) {
                    Text("Automatic · all model languages").tag("")
                    ForEach(library.languages, id: \.self) { code in Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code) }
                }
                Picker("Recognition quality", selection: $beam) {
                    Text("Fast · greedy").tag(1)
                    Text("Balanced · beam 4").tag(4)
                    Text("Thorough · beam 8").tag(8)
                }
                Text("Changes apply to your next recording.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Keyboard shortcuts") {
                ForEach(DictationKeys.Role.allCases, id: \.rawValue) { role in
                    LabeledContent(role.title) {
                        Menu(keys.name(role)) {
                            ForEach(DictationKeys.groups.indices, id: \.self) { index in
                                let group = DictationKeys.groups[index]
                                Menu(group.0) {
                                    ForEach(group.1, id: \.self) { code in
                                        let conflicts = DictationKeys.Role.allCases.filter { other in
                                            other != role && DictationKeys.physical(code).contains { keys.matches(other, $0) }
                                        }
                                        Button {
                                            keys.assign(role, code)
                                        } label: {
                                            let title = DictationKeys.names[code]!
                                            if keys.codes[role.rawValue] == code { Label(title, systemImage: "checkmark") }
                                            else if let other = conflicts.first { Text(title + " · swap with " + other.title) }
                                            else { Text(title) }
                                        }.disabled(conflicts.count > 1)
                                    }
                                }
                            }
                        }.fixedSize()
                    }
                }
                Text("Hold \(keys.name(.talk)) to speak. Tap \(keys.name(.lock)) while holding it to toggle hands-free. Press a typing key to finish.")
                Text("TinyASR takes over the push-to-talk key in every app. Choose a key you don’t need for typing or other shortcuts. Key names use the US layout.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Restore default keys") { keys.save(DictationKeys.defaults) }
                    .disabled(keys.codes == DictationKeys.defaults)
            }
            Section("Second language") {
                Picker("\(keys.name(.second)) + \(keys.name(.talk))", selection: $library.alternate) {
                    Text("Off").tag("")
                    let installed = library.visibleModels(search: "").filter(library.installed)
                    if !library.alternate.isEmpty && !installed.contains(where: { $0.name == library.alternate }) {
                        Text("Not installed · " + library.alternate).tag(library.alternate)
                    }
                    ForEach(installed) { model in
                        Text(library.title(for: model) + (model.isImported ? " (Imported)" : "")).tag(model.name)
                    }
                }
                if !library.alternateLanguages.isEmpty {
                    Picker("Shortcut language", selection: $library.alternateLanguage) {
                        Text("Automatic").tag("")
                        ForEach(library.alternateLanguages, id: \.self) { code in
                            Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                        }
                    }
                }
                Text(library.alternateStatus).font(.caption).foregroundStyle(.secondary)
                if keys.isModifier(.second) {
                    Text("Hold \(keys.name(.second)) first, then press \(keys.name(.talk)). Add \(keys.name(.lock)) for hands-free recording.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Hold \(keys.name(.talk)) and immediately tap \(keys.name(.second)) before recording starts. Increase the hold delay if needed. Pressing \(keys.name(.second)) first types it normally.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Hold to talk") {
                Slider(value: $holdDelay, in: 0.05...0.6, step: 0.05) { Text("Hold delay") }
                Text("Start after \(Int(holdDelay * 1000)) milliseconds").font(.caption).foregroundStyle(.secondary)
                Picker("Recording limit", selection: $recordingLimit) {
                    Text("2 minutes").tag(120.0); Text("5 minutes").tag(300.0); Text("10 minutes").tag(600.0); Text("30 minutes").tag(1800.0)
                }
            }
            Section("Mouse shortcut") {
                Toggle("Use a mouse side button for dictation", isOn: $mouseForwardAsFn).toggleStyle(.switch)
                if mouseForwardAsFn {
                    Picker("Side button", selection: $mouseButton) {
                        Text("Forward · button 4").tag(4)
                        ForEach([3, 5, 6, 7, 8], id: \.self) { number in Text("Button \(number)").tag(number) }
                    }
                    Text("Hold to talk. Use the same hands-free and second language keys. The selected button replaces browser navigation while enabled.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Menu bar") {
                Toggle("Show ASR in the menu bar", isOn: $library.showMenuBarItem)
                    .toggleStyle(.switch)
                if !library.showMenuBarItem {
                    Text("Open TinyASR again to return to settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Recording indicator") {
                Toggle("Show waveform beside the notch", isOn: $showRecordingWaveform)
                    .toggleStyle(.switch)
                Text("Hover at the top center of the screen to pause, finish or cancel. With the waveform off, the menu bar item shows a recording dot when visible.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Live transcript below the notch") {
                Picker("Show transcript", selection: $transcriptMode) {
                    Text("Always").tag(TranscriptMode.always)
                    Text("Only when away from the composer").tag(TranscriptMode.away)
                    Text("Off").tag(TranscriptMode.off)
                }
                Text("The preview shows your latest words without taking focus. It works independently of the waveform.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Text insertion") {
                Text("T3 Code (Beta) supports background typing. Other apps catch up when you return to the original composer. Typing stops dictation. The final transcript is copied to your clipboard.")
                    .foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).disabled(library.engineBusy && library.runtimeStatus != "Loading recognition engine…")
    }
    private var permissions: some View {
        VStack(alignment: .leading, spacing: 18) {
            permissionCard("Microphone", detail: "Capture speech for local recognition.", icon: "mic", allowed: library.microphone, pane: "Privacy_Microphone")
            permissionCard("Accessibility", detail: "Listen for dictation shortcuts and insert text into your focused app.", icon: "hand.point.up.left", allowed: library.accessibility, pane: "Privacy_Accessibility")
            Text("After enabling Accessibility, the dictation shortcut reconnects automatically. No account or API key is required.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
        }.padding(26)
    }
    private func permissionCard(_ title: String, detail: String, icon: String, allowed: Bool, pane: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon).font(.title2).frame(width: 30)
            VStack(alignment: .leading, spacing: 5) { Text(title).font(.headline); Text(detail).font(.callout).foregroundStyle(.secondary) }
            Spacer()
            if allowed { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else { Button("Open Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!) } }
        }.padding(20).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
    }
}
