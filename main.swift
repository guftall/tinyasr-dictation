import AppKit
import AVFoundation
import ApplicationServices
import SwiftUI

private let syntheticEventTag: Int64 = 0x54415352

enum DictationError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): return text } }
}

struct ASRWord: Decodable {
    let text: String
    let join: Bool?
}

struct ASREvent: Decodable {
    let type: String
    let words: [ASRWord]?
    let open: [ASRWord]?
    let tail: [ASRWord]?
}

struct Transcript {
    private var committed: [ASRWord] = []
    private var partial: [ASRWord] = []
    var text: String {
        var result = ""
        for word in committed + partial {
            if !result.isEmpty && word.join != true { result += " " }
            result += word.text
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    mutating func consume(_ json: UnsafePointer<CChar>?) throws {
        guard let json else { throw DictationError.message("TinyASR returned no streaming result.") }
        let events = try JSONDecoder().decode([ASREvent].self, from: Data(String(cString: json).utf8))
        for event in events {
            switch event.type {
            case "commit": committed += event.words ?? []; partial = []
            case "replace": committed = event.words ?? []; partial = []
            case "partial": partial = (event.open ?? []) + (event.tail ?? [])
            default: break
            }
        }
    }
}

final class Recognizer {
    fileprivate let model: OpaquePointer
    init(path: URL = ModelLibrary.selectedPath) throws {
        let directory = Bundle.main.resourceURL!.appendingPathComponent("models")
        let asr = try Data(contentsOf: path)
        let vad = try Data(contentsOf: directory.appendingPathComponent("silero_vad.onnx"))
        var error = [CChar](repeating: 0, count: 2048)
        let loaded = asr.withUnsafeBytes { a in
            vad.withUnsafeBytes { v in
                tinyasr_load(a.bindMemory(to: UInt8.self).baseAddress, a.count,
                             v.bindMemory(to: UInt8.self).baseAddress, v.count, &error, error.count)
            }
        }
        guard let loaded else { throw DictationError.message(String(cString: error)) }
        model = loaded
        tinyasr_set_threads(model, 4)
    }
    deinit { tinyasr_free(model) }
    var languages: [String] {
        (0..<tinyasr_lang_count(model)).compactMap { tinyasr_lang(model, $0).map { String(cString: $0) } }
    }
}

final class AudioConverter {
    let converter: AVAudioConverter
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    init(from source: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: source, to: format) else {
            throw DictationError.message("Could not convert microphone audio to 16 kHz.")
        }
        self.converter = converter
    }
    func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16000 / input.format.sampleRate)) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw DictationError.message("Could not allocate audio buffer.")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        if status == .error { throw DictationError.message("Audio conversion failed.") }
        return output
    }
}

// Only the recognition queue accesses the converter and TinyASR session.
final class RecognitionStream {
    private let recognizer: Recognizer
    private let session: OpaquePointer
    private let converter: AudioConverter
    private var transcript = Transcript()
    private var finished = false
    init(recognizer: Recognizer, language: String, format: AVAudioFormat) throws {
        self.recognizer = recognizer
        converter = try AudioConverter(from: format)
        let configuredBeam = UserDefaults.standard.integer(forKey: "beamWidth")
        guard let session = tinyasr_session_new(recognizer.model, language, nil, nil, UInt32([1, 4, 8].contains(configuredBeam) ? configuredBeam : 4), 0) else {
            throw DictationError.message("Could not start TinyASR streaming.")
        }
        self.session = session
    }
    deinit { tinyasr_session_free(session) }
    func push(_ buffer: AVAudioPCMBuffer, meter: ((CGFloat) -> Void)? = nil) throws -> String {
        guard !finished else { return transcript.text }
        let pcm = try converter.convert(buffer)
        if pcm.frameLength > 0, let samples = pcm.floatChannelData?[0] {
            meter?(RecordingIndicator.level(UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength))))
            try transcript.consume(tinyasr_session_push(session, samples, Int(pcm.frameLength)))
        }
        return transcript.text
    }
    func finish() throws -> String {
        if !finished {
            finished = true
            try transcript.consume(tinyasr_session_finish(session))
        }
        return transcript.text
    }
}

// Closing the gate orders all accepted audio before the queue's finalization job.
final class Microphone {
    private let engine = AVAudioEngine()
    private let gate = NSLock()
    private var accepting = false
    var format: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let input = engine.inputNode
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw DictationError.message("No microphone input is available.")
        }
        accepting = true
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            self.gate.lock()
            defer { self.gate.unlock() }
            guard self.accepting,
                  let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
            copy.frameLength = buffer.frameLength
            let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for index in 0..<source.count {
                if let from = source[index].mData, let to = destination[index].mData {
                    memcpy(to, from, Int(source[index].mDataByteSize))
                }
            }
            onBuffer(copy)
        }
        do { try engine.start() }
        catch { stop(); throw error }
    }
    func stop() {
        gate.lock()
        accepting = false
        gate.unlock()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }
}

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

private func focusedElement() -> AXUIElement? {
    if let app = NSWorkspace.shared.frontmostApplication {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        if let value = attribute(application, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            return (value as! AXUIElement)
        }
    }
    if let value = attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
        return (value as! AXUIElement)
    }
    return nil
}

private func selectedRange(_ element: AXUIElement) -> CFRange? {
    guard let value = attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var range = CFRange()
    guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
    return range
}

private func editorText(_ element: AXUIElement) -> String? {
    guard let value = attribute(element, kAXValueAttribute) as? String else { return nil }
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    // T3's empty contenteditable exposes one virtual newline that disappears on input.
    if value == "\n", NSRunningApplication(processIdentifier: pid)?.bundleURL?.lastPathComponent == "T3 Code (Beta).app" {
        return ""
    }
    return value
}

private let typingSource = CGEventSource(stateID: .privateState)

private func postKey(_ key: CGKeyCode, down: Bool, flags: CGEventFlags) {
    let event = CGEvent(keyboardEventSource: typingSource, virtualKey: key, keyDown: down)
    event?.flags = flags
    event?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
    event?.post(tap: .cghidEventTap)
}

private func sendKey(_ key: CGKeyCode, flags: CGEventFlags = []) {
    for isDown in [true, false] {
        postKey(key, down: isDown, flags: flags)
    }
}

private func selectBackwards(_ characters: Int) {
    for _ in 0..<characters { sendKey(123, flags: .maskShift) }
}

// Owns one range, and stops immediately if the user edits or moves the caret.
final class StreamingInsertion {
    private let element: AXUIElement
    private let prefix: String
    private let suffix: String
    private let originalRange: CFRange
    private let readableSelection: Bool
    private var inserted = ""
    private var hasInserted = false
    private var pending: String?
    private var inFlight = false
    private var stopped = false
    private var selecting = false
    private var finishHandler: (() -> Void)?
    var onInterruption: ((String) -> Void)?

    init() throws {
        guard AXIsProcessTrusted() else {
            throw DictationError.message("Enable TinyASR Dictation in System Settings > Privacy & Security > Accessibility to use Fn and stream into T3.")
        }
        guard let element = focusedElement() else {
            throw DictationError.message("Focus a message composer before holding Fn.")
        }
        let value = editorText(element)
        let selection = selectedRange(element)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        // ChatGPT exposes a value and range, but its value after paste does not
        // reliably represent the visible composer. Use the keyboard path there.
        let keyboardOnly = ["com.openai.chat", "com.openai.codex"].contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        let valid = !keyboardOnly && value != nil && selection != nil && selection!.location >= 0 && selection!.length >= 0 && selection!.location + selection!.length <= (value! as NSString).length
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        guard valid || [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else {
            throw DictationError.message("The focused control is not a text input. Click inside the message composer and hold Fn.")
        }
        readableSelection = valid
        let initialValue = valid ? value! : ""
        let range = valid ? selection! : CFRange(location: 0, length: 0)
        self.element = element
        originalRange = range
        prefix = (initialValue as NSString).substring(to: range.location)
        suffix = (initialValue as NSString).substring(from: range.location + range.length)
        originalValue = initialValue
    }
    private let originalValue: String
    private var expectedValue: String { hasInserted ? prefix + inserted + suffix : originalValue }
    private var expectedSelection: CFRange {
        hasInserted ? CFRange(location: originalRange.location + (inserted as NSString).length, length: 0) : originalRange
    }
    private func stillFocused() -> Bool {
        guard let focused = focusedElement() else { return false }
        return CFEqual(focused, element)
    }
    private func unchanged() -> Bool {
        if !readableSelection { return stillFocused() }
        guard stillFocused(), editorText(element) == expectedValue,
              let range = selectedRange(element) else { return false }
        let expected = expectedSelection
        return range.location == expected.location && range.length == expected.length
    }
    func update(_ text: String) {
        guard !stopped else { return }
        pending = text
        drain()
    }
    func finish(_ text: String, completion: @escaping () -> Void) {
        guard !stopped else { completion(); return }
        finishHandler = completion
        update(text)
    }
    func cancel() {
        stopped = true
        releaseShift()
        pending = nil
        finishHandler?()
        finishHandler = nil
    }
    private func interrupt(_ reason: String) {
        cancel()
        onInterruption?(reason)
    }
    private func drain() {
        guard !stopped, !inFlight else { return }
        guard let text = pending else {
            if let completion = finishHandler { finishHandler = nil; stopped = true; completion() }
            return
        }
        pending = nil
        if text == inserted { drain(); return }
        guard unchanged() else { interrupt("Streaming stopped because focus, text, or cursor changed."); return }
        var replacement = text
        var oldTail = ""
        if hasInserted {
            let common = zip(inserted, text).prefix(while: { $0 == $1 }).count
            oldTail = String(inserted.dropFirst(common))
            replacement = String(text.dropFirst(common))
            // The caret is already at our previous insertion's end. Keep the unchanged
            // prefix and select only the suffix being revised, including composed characters.
        }
        inFlight = true
        let replacementText = replacement
        if oldTail.isEmpty {
            paste(replacementText, fullText: text)
        } else {
            let range = CFRange(location: originalRange.location + (inserted as NSString).length - (oldTail as NSString).length,
                                length: (oldTail as NSString).length)
            selectTail(oldTail.count, expectedRange: range) { self.paste(replacementText, fullText: text) }
        }
    }
    private func releaseShift() {
        if selecting { postKey(56, down: false, flags: []); selecting = false }
    }
    private func selectTail(_ count: Int, expectedRange: CFRange, completion: @escaping () -> Void) {
        selecting = true
        postKey(56, down: true, flags: .maskShift)
        func step(_ remaining: Int) {
            guard !self.stopped, self.stillFocused(), !self.readableSelection || editorText(self.element) == self.expectedValue else {
                self.releaseShift()
                if !self.stopped { self.interrupt("Selection stopped because focus or text changed.") }
                return
            }
            if remaining > 0 {
                sendKey(123, flags: .maskShift)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { step(remaining - 1) }
            } else {
                self.releaseShift()
                func verifySelection(_ retries: Int) {
                    guard !self.stopped else { return }
                    guard self.stillFocused(), !self.readableSelection || editorText(self.element) == self.expectedValue else {
                        self.interrupt("Selection stopped because focus or text changed.")
                        return
                    }
                    if self.readableSelection {
                        let actual = selectedRange(self.element)
                        guard actual?.location == expectedRange.location, actual?.length == expectedRange.length else {
                            guard retries > 0 else {
                                self.interrupt("The editor refused the correction selection. Transcript copied on release.")
                                return
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { verifySelection(retries - 1) }
                            return
                        }
                    }
                    completion()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { verifySelection(5) }
            }
        }
        step(count)
    }
    private func paste(_ replacement: String, fullText text: String) {
        guard !stopped, stillFocused() else { return }
        let expected = prefix + text + suffix
        // Chromium can acknowledge AXSelectedText writes without editing its contenteditable.
        // Paste through the editor's normal input path, then verify the actual value.
        if !replacement.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(replacement, forType: .string)
        }
        sendKey(replacement.isEmpty ? 51 : 9, flags: replacement.isEmpty ? [] : .maskCommand)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.settle(text: text, expected: expected, attempt: 0) }
    }
    private func settle(text: String, expected: String, attempt: Int) {
        guard !stopped else { inFlight = false; return }
        guard stillFocused() else { inFlight = false; interrupt("Streaming stopped because focus changed."); return }
        if !readableSelection {
            inserted = text
            hasInserted = true
            inFlight = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.drain() }
            return
        }
        if editorText(element) == expected {
            let end = CFRange(location: originalRange.location + (text as NSString).length, length: 0)
            guard let actualRange = selectedRange(element), actualRange.location == end.location, actualRange.length == 0 else {
                if attempt < 12 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.settle(text: text, expected: expected, attempt: attempt + 1) }
                } else { inFlight = false; interrupt("The cursor changed while inserting text.") }
                return
            }
            inserted = text
            hasInserted = true
            inFlight = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.drain() }
        } else if attempt < 12 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.settle(text: text, expected: expected, attempt: attempt + 1) }
        } else {
            inFlight = false
            interrupt("The input changed or refused the update. Transcript copied on release.")
        }
    }
}

struct FnGesture {
    enum Action { case start, lockChanged, finish, passThrough }
    private(set) var down = false
    private(set) var active = false
    private(set) var locked = false

    mutating func fn(_ pressed: Bool, shift: Bool = false) -> Action? {
        guard pressed != down else { return nil }
        down = pressed
        if !pressed { return active && !locked ? finish() : nil }
        if locked { return finish() }
        active = true
        locked = shift
        return .start
    }

    mutating func shiftPressed() -> Action? {
        guard down, active else { return nil }
        locked.toggle()
        return .lockChanged
    }

    mutating func finish() -> Action {
        active = false
        locked = false
        return .finish
    }
}

final class FnShortcut {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var gesture = FnGesture()
    var locked: Bool { gesture.locked }
    var onAction: ((FnGesture.Action) -> Void)?
    var isRecording: (() -> Bool)?
    func clearGesture() { _ = gesture.finish() }
    var onTyping: (() -> Void)?
    var enabled: Bool { tap != nil }
    func start() -> Bool {
        if tap != nil { return true }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue) | (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return Unmanaged<FnShortcut>.fromOpaque(context).takeUnretainedValue().handle(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            gesture = FnGesture()
            onAction?(.finish)
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard event.getIntegerValueField(.eventSourceUserData) != syntheticEventTag else {
            return Unmanaged.passUnretained(event)
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged {
            if key == 63 {
                if let action = gesture.fn(event.flags.contains(.maskSecondaryFn), shift: event.flags.contains(.maskShift)) {
                    if action == .start && isRecording?() == true { onAction?(gesture.finish()) }
                    else { onAction?(action) }
                }
                return nil
            }
            let modifier: CGEventFlags
            switch key {
            case 56, 60: modifier = .maskShift
            case 54, 55: modifier = .maskCommand
            case 58, 61: modifier = .maskAlternate
            case 59, 62: modifier = .maskControl
            case 57: modifier = .maskAlphaShift
            default: return Unmanaged.passUnretained(event)
            }
            if event.flags.contains(modifier) || key == 57 {
                if modifier == .maskShift, gesture.down {
                    if let action = gesture.shiftPressed() { onAction?(action) }
                } else if gesture.active || isRecording?() == true {
                    clearGesture()
                    onAction?(.passThrough)
                }
            }
        } else if type == .keyDown {
            if gesture.active || isRecording?() == true {
                clearGesture()
                onAction?(.passThrough)
            } else { DispatchQueue.main.async { self.onTyping?() } }
        } else if type == .leftMouseDown || type == .rightMouseDown {
            DispatchQueue.main.async { self.onTyping?() }
        }
        return Unmanaged.passUnretained(event)
    }
    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let library = ModelLibrary()
    private var window: NSWindow?
    private var item: NSStatusItem!
    private let shortcut = FnShortcut()
    private let indicator = RecordingIndicator()
    private var microphone: Microphone?
    private var insertion: StreamingInsertion?
    private var recognizer: Recognizer?
    private var stream: RecognitionStream?
    private let worker = DispatchQueue(label: "tinyasr.recognition", qos: .userInitiated)
    private var desiredRecording = false {
        didSet { if !desiredRecording { shortcut.clearGesture() } }
    }
    private var starting = false
    private var finishing = false
    private var testingWithFn = false
    private var holdGeneration = 0
    private var recordingID = UUID()
    private var lastTranscript = ""
    private var insertionFailure: String?
    private var permissionTimer: Timer?
    private var limitTimer: Timer?
    private let toggleItem = NSMenuItem(title: "Start streaming (hold Fn)", action: #selector(toggle), keyEquivalent: "")
    private let statusItem = NSMenuItem(title: "Loading model…", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["beamWidth": 4, "holdDelay": 0.15, "recordingLimit": 600.0])
        configureMainMenu()
        library.startTest = { [weak self] in self?.startTest() }
        library.stopTest = { [weak self] in self?.stopTest() }
        library.onSelect = { [weak self] name, completion in self?.loadModel(name, completion: completion) }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "ASR"
        let menu = NSMenu()
        toggleItem.target = self
        toggleItem.isEnabled = false
        menu.addItem(toggleItem)
        menu.addItem(statusItem)
        let settings = NSMenuItem(title: "Open TinyASR…", action: #selector(openWindow), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        for (title, action) in [("Copy last transcript", #selector(copyTranscript)), ("Enable Fn and streaming…", #selector(requestAccessibility))] {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit TinyASR Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        shortcut.isRecording = { [weak self] in self?.desiredRecording == true }
        shortcut.onAction = { [weak self] action in self?.fnChanged(action) }
        shortcut.onTyping = { [weak self] in self?.userInterrupted() }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, AXIsProcessTrusted() else { return }
            if self.shortcut.start() { self.permissionTimer?.invalidate(); self.permissionTimer = nil; self.readyStatus() }
        }
        if AXIsProcessTrusted() { _ = shortcut.start() }
        worker.async {
            do {
                self.recognizer = try Recognizer()
                DispatchQueue.main.async {
                    self.library.languages = self.recognizer?.languages ?? []
                    self.toggleItem.isEnabled = true
                    self.readyStatus()
                    if CommandLine.arguments.contains("--test-focused-insertion") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.runInsertionTest() }
                        return
                    }
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async {
                            self.writeRuntimeStatus()
                            if !AXIsProcessTrusted() { self.requestAccessibility() }
                        } }
                    } else if !AXIsProcessTrusted() { self.requestAccessibility() }
                    self.openWindow()
                }
            } catch { DispatchQueue.main.async { self.showError(error.localizedDescription) } }
        }
    }
    func applicationWillTerminate(_ notification: Notification) { microphone?.stop() }
    private func configureMainMenu() {
        let main = NSMenu()
        let application = NSMenuItem()
        let appMenu = NSMenu()
        let show = NSMenuItem(title: "Open TinyASR", action: #selector(openWindow), keyEquivalent: ",")
        show.target = self
        appMenu.addItem(show)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide TinyASR", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit TinyASR", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        application.submenu = appMenu
        main.addItem(application)
        let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        edit.submenu = editMenu
        main.addItem(edit)
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApplication.shared.mainMenu = main
        NSApplication.shared.windowsMenu = windowMenu
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWindow()
        return true
    }
    @objc private func openWindow() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = "TinyASR Dictation"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LibraryWindow(library: library))
            window.center()
            self.window = window
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    private func loadModel(_ name: String, completion: @escaping (Result<[String], Error>) -> Void) {
        guard microphone == nil, !starting, !finishing else {
            completion(.failure(DictationError.message("Finish dictation before changing models.")))
            return
        }
        toggleItem.isEnabled = false
        library.engineBusy = true
        worker.async {
            let result = Result { try Recognizer(path: ModelLibrary.path(for: name)) }
            DispatchQueue.main.async {
                switch result {
                case .success(let recognizer):
                    self.recognizer = recognizer
                    UserDefaults.standard.set(name, forKey: "selectedModel")
                    completion(.success(recognizer.languages))
                case .failure(let error): completion(.failure(error))
                }
                self.toggleItem.isEnabled = true
                self.readyStatus()
            }
        }
    }
    private func readyStatus() {
        guard toggleItem.isEnabled, microphone == nil, !starting, !finishing else { return }
        statusItem.title = shortcut.enabled ? "Ready · hold Fn to stream" : "Enable Accessibility in ASR menu"
        writeRuntimeStatus()
    }
    private func writeRuntimeStatus() {
        library.runtimeStatus = statusItem.title
        library.engineBusy = microphone != nil || starting || finishing || !toggleItem.isEnabled
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TinyASR Dictation")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state: [String: Any] = ["accessibility": AXIsProcessTrusted(), "fnShortcut": shortcut.enabled,
                                    "microphoneAuthorized": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                                    "modelReady": toggleItem.isEnabled, "pid": ProcessInfo.processInfo.processIdentifier,
                                    "status": statusItem.title, "selectedModel": ModelLibrary.selectedName]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("status.json"), options: .atomic)
        }
    }
    @objc func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    func windowWillClose(_ notification: Notification) {
        stopTest()
        NSApp.setActivationPolicy(.accessory)
    }
    func windowDidMiniaturize(_ notification: Notification) { stopTest() }
    func applicationDidHide(_ notification: Notification) { stopTest() }
    private func startTest(withFn: Bool = false) {
        guard !starting, !finishing, microphone == nil, !library.engineBusy, library.busyModel == nil,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        holdGeneration += 1
        desiredRecording = true
        testingWithFn = withFn
        library.testing = true
        library.beginTestDraft()
        startRecording(test: true)
    }
    private func stopTest() {
        guard library.testing, !finishing else { return }
        desiredRecording = false
        stop()
    }
    private func fnChanged(_ action: FnGesture.Action) {
        switch action {
        case .finish, .passThrough:
            // A forwarded keystroke can immediately edit or submit the live draft.
            if action == .passThrough { insertion?.cancel() }
            holdGeneration += 1
            desiredRecording = false
            stop()
        case .lockChanged:
            if microphone != nil { indicator.setLocked(shortcut.locked); listeningStatus() }
        case .start:
            guard !desiredRecording, !starting, !finishing, !library.testing else {
                shortcut.clearGesture()
                return
            }
            holdGeneration += 1
            let generation = holdGeneration
            let test = library.testPageVisible && window?.isKeyWindow == true
            DispatchQueue.main.asyncAfter(deadline: .now() + UserDefaults.standard.double(forKey: "holdDelay")) {
                guard generation == self.holdGeneration else { return }
                if test {
                    if self.library.testPageVisible && self.window?.isKeyWindow == true { self.startTest(withFn: true) }
                    if !self.desiredRecording { self.shortcut.clearGesture() }
                    return
                }
                self.desiredRecording = true
                self.begin()
            }
        }
    }
    private func listeningStatus() {
        let mode = library.testing ? "Listening" : "Streaming into input"
        let hint = shortcut.locked ? "press any key to finish" :
            (library.testing && !testingWithFn ? "click Stop to finish" : "release Fn to finish")
        statusItem.title = "\(mode) · \(hint)"
        writeRuntimeStatus()
    }
    private func userInterrupted() {
        guard !library.testing else { return }
        holdGeneration += 1
        guard microphone != nil || starting else { shortcut.clearGesture(); return }
        insertion?.cancel()
        desiredRecording = false
        stop()
        statusItem.title = "Streaming stopped · keyboard or focus changed"
    }
    @objc func toggle() {
        if library.testing { stopTest(); return }
        desiredRecording.toggle()
        if desiredRecording { begin() } else { stop() }
    }
    private func begin() {
        guard library.busyModel == nil else { desiredRecording = false; return }
        guard toggleItem.isEnabled, !starting, !finishing, microphone == nil else { desiredRecording = false; return }
        guard AXIsProcessTrusted() else { desiredRecording = false; requestAccessibility(); return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: startRecording()
        case .notDetermined:
            starting = true
            AVCaptureDevice.requestAccess(for: .audio) { granted in DispatchQueue.main.async {
                self.starting = false
                // Permission dialogs change focus. Require a fresh hold after granting access.
                self.desiredRecording = false
                self.statusItem.title = granted ? "Microphone enabled · focus T3 and hold Fn" : "Enable Microphone access in System Settings"
            } }
        default:
            desiredRecording = false
            showError("Enable TinyASR Dictation in System Settings > Privacy & Security > Microphone.")
        }
    }
    private func startRecording(attempt: Int = 0, targetPID: pid_t? = nil, test: Bool = false) {
        let target = targetPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard desiredRecording, test || target == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            starting = false
            desiredRecording = false
            return
        }
        if !test && focusedElement() == nil && attempt < 8 {
            starting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.startRecording(attempt: attempt + 1, targetPID: target)
            }
            return
        }
        starting = false
        do {
            insertionFailure = nil
            let insertion = test ? nil : try StreamingInsertion()
            let microphone = Microphone()
            let format = microphone.format
            guard format.sampleRate > 0 else { throw DictationError.message("No microphone input is available.") }
            starting = true
            if test {
                statusItem.title = "Starting microphone…"
                writeRuntimeStatus()
            }
            self.insertion = insertion
            insertion?.onInterruption = { [weak self] reason in
                guard let self else { return }
                self.desiredRecording = false
                self.insertionFailure = reason
                self.stop()
                self.statusItem.title = reason
                self.writeRuntimeStatus()
            }
            let id = UUID()
            recordingID = id
            let selectedLanguage = library.language
            worker.async {
                let result = Result { try RecognitionStream(recognizer: self.recognizer!, language: selectedLanguage, format: format) }
                DispatchQueue.main.async {
                    self.starting = false
                    guard self.desiredRecording, self.recordingID == id else {
                        self.insertion?.cancel()
                        if test { self.library.testing = false; self.readyStatus() }
                        return
                    }
                    switch result {
                    case .failure(let error): self.desiredRecording = false; self.showError(error.localizedDescription)
                    case .success(let stream):
                        self.stream = stream
                        self.microphone = microphone
                        do {
                            try microphone.start { buffer in
                                self.worker.async {
                                    do {
                                        let text = try stream.push(buffer) { level in
                                            DispatchQueue.main.async {
                                                guard self.recordingID == id, self.microphone != nil else { return }
                                                self.indicator.append(level)
                                            }
                                        }
                                        DispatchQueue.main.async {
                                            guard self.recordingID == id else { return }
                                            if test {
                                                self.library.applyTestText(text)
                                                return
                                            }
                                            self.lastTranscript = text
                                            self.insertion?.update(text)
                                        }
                                    } catch { DispatchQueue.main.async { self.failRecording(error, id: id) } }
                                }
                            }
                            self.indicator.start(statusButton: self.item.button, locked: self.shortcut.locked)
                            self.toggleItem.title = "Stop streaming"
                            self.listeningStatus()
                            self.limitTimer = Timer.scheduledTimer(withTimeInterval: max(120, UserDefaults.standard.double(forKey: "recordingLimit")), repeats: false) { _ in self.desiredRecording = false; self.stop() }
                        } catch { self.microphone = nil; self.stream = nil; self.desiredRecording = false; self.showError(error.localizedDescription) }
                    }
                }
            }
        } catch { desiredRecording = false; showError(error.localizedDescription) }
    }
    private func failRecording(_ error: Error, id: UUID) {
        guard recordingID == id, microphone != nil else { return }
        insertion?.cancel()
        desiredRecording = false
        stop()
        statusItem.title = error.localizedDescription
    }
    private func stop() {
        guard let microphone, let stream else { return }
        self.microphone = nil
        self.stream = nil
        indicator.hide()
        microphone.stop()
        limitTimer?.invalidate()
        limitTimer = nil
        finishing = true
        item.button?.title = "ASR…"
        statusItem.title = "Finishing current phrase…"
        writeRuntimeStatus()
        let id = recordingID
        worker.async {
            let result = Result { try stream.finish() }
            DispatchQueue.main.async {
                guard self.recordingID == id else { return }
                switch result {
                case .success(let text):
                    if self.library.testing {
                        self.library.applyTestText(text)
                        self.finished()
                        return
                    }
                    self.lastTranscript = text
                    self.insertion?.finish(text) { self.finished() }
                case .failure(let error): self.insertion?.cancel(); self.finished(); self.showError(error.localizedDescription)
                }
            }
        }
    }
    private func finished() {
        let test = library.testing
        if test { library.testing = false } else { copyTranscript() }
        finishing = false
        insertion = nil
        item.button?.title = "ASR"
        toggleItem.title = "Start streaming (hold Fn)"
        if test {
            statusItem.title = library.testTranscript.isEmpty ? "No speech detected · try again" : "Test complete"
            writeRuntimeStatus()
            return
        }
        statusItem.title = insertionFailure ?? (lastTranscript.isEmpty ? "No speech detected · hold Fn to retry" : "Ready · transcript also copied")
        writeRuntimeStatus()
    }
    @objc func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastTranscript, forType: .string)
    }
    private func showError(_ text: String) {
        if library.testing && !finishing { library.testing = false }
        statusItem.title = text
        writeRuntimeStatus()
        NSSound.beep()
    }

    private func runInsertionTest() {
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TinyASR Dictation")
        func report(_ result: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: directory.appendingPathComponent("insertion-test.json"), options: .atomic)
            }
            NSApplication.shared.terminate(nil)
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleURL?.lastPathComponent == "T3 Code (Beta).app",
              let element = focusedElement(), let original = editorText(element),
              let range = selectedRange(element) else {
            let focused = focusedElement()
            report(["passed": false, "error": "Focus T3's message input before starting the insertion test.",
                    "frontmost": NSWorkspace.shared.frontmostApplication?.bundleURL?.lastPathComponent ?? "none",
                    "focusedRole": focused.flatMap { attribute($0, kAXRoleAttribute) as? String } ?? "none",
                    "hasValue": focused.flatMap { attribute($0, kAXValueAttribute) as? String } != nil,
                    "hasSelection": focused.flatMap { selectedRange($0) } != nil])
            return
        }
        do {
            let insertion = try StreamingInsertion()
            self.insertion = insertion
            insertion.onInterruption = { reason in
                report(["passed": false, "error": reason,
                        "originalLength": (original as NSString).length,
                        "actualLength": ((attribute(element, kAXValueAttribute) as? String ?? "") as NSString).length,
                        "selectionStart": range.location, "selectionLength": range.length])
            }
            let prefix = (original as NSString).substring(to: range.location)
            let suffix = (original as NSString).substring(from: range.location + range.length)
            let selected = (original as NSString).substring(with: NSRange(location: range.location, length: range.length))
            insertion.update("TinyASR streaming test")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard editorText(element) == prefix + "TinyASR streaming test" + suffix else {
                    report(["passed": false, "error": "Initial streaming text did not appear."]); return
                }
                insertion.update("TinyASR live insertion works.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    guard editorText(element) == prefix + "TinyASR live insertion works." + suffix else {
                        report(["passed": false, "error": "Streaming correction did not appear."]); return
                    }
                    insertion.finish(selected) {
                        if range.length > 0 { selectBackwards(selected.count) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            let actual = selectedRange(element)
                            let restored = editorText(element) == original && actual?.location == range.location && actual?.length == range.length
                            report(["passed": restored, "inserted": true, "corrected": true, "restoredOriginal": restored])
                        }
                    }
                }
            }
        } catch { report(["passed": false, "error": error.localizedDescription]) }
    }
}

func streamFile(_ url: URL, language: String, emitUpdates: Bool) throws -> String {
    let recognizer = try Recognizer()
    let file = try AVAudioFile(forReading: url)
    let stream = try RecognitionStream(recognizer: recognizer, language: language, format: file.processingFormat)
    var previous = ""
    var frames: Int64 = 0
    func emit(_ text: String, final: Bool) throws {
        guard emitUpdates else { return }
        let data = try JSONSerialization.data(withJSONObject: ["text": text, "final": final, "audioSeconds": Double(frames) / file.processingFormat.sampleRate], options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        fflush(stdout)
    }
    while frames < file.length {
        let count = AVAudioFrameCount(min(2048, file.length - frames))
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
        try file.read(into: buffer, frameCount: count)
        guard buffer.frameLength > 0 else { break }
        frames += Int64(buffer.frameLength)
        let text = try stream.push(buffer)
        if text != previous { try emit(text, final: false); previous = text }
    }
    let final = try stream.finish()
    try emit(final, final: true)
    return final
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--validate-model" {
    do {
        _ = try Recognizer(path: URL(fileURLWithPath: CommandLine.arguments[2]))
        exit(0)
    } catch { exit(1) }
} else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--test-model-import" {
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Imported")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let raw = root.appendingPathComponent("Example.tzf")
        let compressed = raw.appendingPathExtension("gz")
        try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[2]), to: compressed)
        try ModelLibrary.copyModel(compressed, into: folder)
        try fm.removeItem(at: compressed)
        let stored = folder.appendingPathComponent("Example.tzf")
        try fm.copyItem(at: stored, to: raw)
        try ModelLibrary.copyModel(raw, into: folder)
        try fm.removeItem(at: raw)
        let models = try ModelLibrary.importedModels(in: folder)
        precondition(models.count == 1 && models[0].isImported && models[0].title == "Example")
        precondition(ModelLibrary.path(for: models[0].name) == ModelLibrary.imports.appendingPathComponent("Example.tzf"))
        try Data("invalid".utf8).write(to: raw)
        do {
            try ModelLibrary.copyModel(raw, into: folder)
            throw DictationError.message("Invalid import was accepted")
        } catch DictationError.message(let message) where message.contains("could not load") {}
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(files == ["Example.tzf"])
        try fm.removeItem(at: raw)
        try fm.copyItem(at: stored, to: raw)
        try fm.removeItem(at: stored)
        try ModelLibrary.copyModel(raw, into: folder)
        try fm.removeItem(at: raw)
        let loaded = try Recognizer(path: stored)
        let suite = "TinyASR-rename-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalogModel = RemoteModel(name: "en-fa.tzf.gz", sha: "", size: 1)
        defaults.set([catalogModel.name: "Old alias"], forKey: "modelDisplayTitles")
        let library = ModelLibrary(preferences: defaults)
        library.models = [catalogModel]
        library.selected = catalogModel.name
        precondition(library.selectedTitle == catalogModel.title)
        library.rename(catalogModel, to: "New alias")
        precondition(library.title(for: catalogModel) == catalogModel.title)
        precondition(library.visibleModels(search: "alias").isEmpty)
        print("PASS: catalog names ignore saved aliases and reject renaming")
        let other = RemoteModel(name: "Imported/Example (2).tzf", sha: "", size: 1)
        library.rename(models[0], to: "  فارسی / English  ")
        library.rename(other, to: "Work")
        let reopened = ModelLibrary(preferences: defaults)
        reopened.models = models + [other]
        reopened.selected = models[0].name
        precondition(reopened.selectedTitle == "فارسی / English")
        precondition(reopened.visibleModels(search: "Work").first?.name == other.name)
        reopened.rename(models[0], to: models[0].title)
        precondition(reopened.selectedTitle == "Example" && reopened.title(for: other) == "Work")
        print("PASS: independent custom titles, persistence, search, reset")
        print("PASS: compressed and raw imports, duplicate, invalid file, reload after source removal", loaded.languages)
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--test-fn") {
    var g = FnGesture()
    for shiftFirst in [true, false] {
        precondition(g.fn(true, shift: shiftFirst) == .start)
        if !shiftFirst { precondition(g.shiftPressed() == .lockChanged) }
        precondition(g.fn(false) == nil && g.locked)
        precondition(g.fn(true) == .finish)
        precondition(g.fn(false) == nil && !g.active)
    }
    precondition(g.fn(true) == .start)
    precondition(g.fn(false) == .finish)
    precondition(g.fn(true, shift: true) == .start)
    precondition(g.finish() == .finish)
    precondition(g.fn(false) == nil && !g.locked)
    let shortcut = FnShortcut()
    var actions: [FnGesture.Action] = []
    shortcut.onAction = { actions.append($0) }
    func simulate(_ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags = [], synthetic: Bool = false, repeatKey: Bool = false) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
        event.flags = flags
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag) }
        if repeatKey { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return shortcut.handle(type, event) == nil
    }
    for count in [2, 3] {
        precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
        for tap in 1...count {
            let shift: CGKeyCode = tap == 2 ? 60 : 56
            precondition(!simulate(.flagsChanged, shift, [.maskShift, .maskSecondaryFn]))
            precondition(!simulate(.flagsChanged, shift, .maskSecondaryFn))
            precondition(shortcut.locked == (tap % 2 == 1))
        }
        precondition(simulate(.flagsChanged, 63))
        if count == 3 {
            precondition(shortcut.locked)
            precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
            precondition(simulate(.flagsChanged, 63))
        }
        precondition(actions == [.start] + Array(repeating: .lockChanged, count: count) + [.finish])
        actions.removeAll()
    }
    for key: CGKeyCode in [36, 49, 0] {
        actions.removeAll()
        precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
        precondition(!simulate(.flagsChanged, 60, [.maskShift, .maskSecondaryFn]))
        precondition(simulate(.flagsChanged, 63, .maskShift))
        precondition(!simulate(.flagsChanged, 60))
        precondition(!simulate(.flagsChanged, 56, .maskShift, synthetic: true))
        precondition(!simulate(.keyDown, 123, synthetic: true))
        precondition(shortcut.locked)
        precondition(!simulate(.keyDown, key))
        precondition(!simulate(.keyDown, key, repeatKey: true))
        precondition(!simulate(.keyUp, key))
        precondition(!simulate(.keyDown, key))
        precondition(actions == [.start, .lockChanged, .passThrough])
    }
    print("PASS: hold, repeated Shift toggles, both chord orders, Fn stop, forwarded Return, Space, letter, repeats and synthetic edits")
} else if CommandLine.arguments.contains("--test-composer") {
    _ = NSApplication.shared
    let suite = "TinyASR-language-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("en", forKey: "language")
    let library = ModelLibrary(preferences: defaults)
    library.languages = ["en", "ru", "uk"]
    precondition(library.language == "en")
    let first = library.selected
    let second = "Imported/second.tzf"
    library.selected = second
    library.languages = ["en", "fa"]
    precondition(library.language.isEmpty)
    library.language = "fa"
    library.selected = first
    library.languages = ["en", "ru", "uk"]
    precondition(library.language == "en")
    let reopened = ModelLibrary(preferences: defaults)
    reopened.selected = second
    reopened.languages = ["en"]
    precondition(reopened.language.isEmpty)
    reopened.languages = ["en", "fa"]
    precondition(reopened.language == "fa")
    reopened.language = ""
    let reset = ModelLibrary(preferences: defaults)
    reset.languages = ["en", "fa"]
    reset.selected = second
    precondition(reset.language.isEmpty)
    reset.selected = first
    precondition(reset.language == "en")
    print("PASS: language migration, independent models, relaunch, fallback and Automatic")
    let editor = NSTextView()
    library.composer = editor
    let clipboard = NSPasteboard.general.changeCount
    library.testTranscript = "🎤 old draft"
    editor.string = library.testTranscript
    editor.setSelectedRange((editor.string as NSString).range(of: "old"))
    library.beginTestDraft()
    library.applyTestText("one")
    precondition(editor.string == "🎤 one draft")
    library.applyTestText("two words")
    precondition(editor.string == "🎤 two words draft")
    library.beginTestDraft()
    library.applyTestText(" here")
    precondition(editor.string == "🎤 two words here draft")
    library.applyTestText("")
    precondition(editor.string == "🎤 two words draft")
    precondition(NSPasteboard.general.changeCount == clipboard)
    for query in ["", "en"] {
        let models = library.visibleModels(search: query)
        precondition(models.map(\.name) == (models.filter(library.installed) + models.filter { !library.installed($0) }).map(\.name))
        print("Installed first:", models.prefix(while: library.installed).map(\.name))
    }
    print("PASS: composer selection, correction, caret, empty result and clipboard.")
} else if CommandLine.arguments.contains("--test-download-cancel") {
    Task { @MainActor in
        do {
            let library = ModelLibrary()
            guard let model = library.models.first(where: { $0.name == "en-fa.tzf.gz" }) else {
                throw DictationError.message("Check for updates first to cache the catalog.")
            }
            let file = ModelLibrary.path(for: model.name)
            let manifest = ModelLibrary.directory.appendingPathComponent("installed.json")
            let before = try Data(contentsOf: file)
            let metadata = try Data(contentsOf: manifest)
            library.engineBusy = false
            // A failed cancellation must never install the test download.
            library.download(RemoteModel(name: model.name, sha: "", size: model.size))
            var cancelled = false
            while library.busyModel != nil {
                if let progress = library.transfer, progress.received > 0, progress.received < progress.total {
                    print("Cancelling at \(progress.received) of \(progress.total) bytes")
                    library.cancelDownload()
                    cancelled = true
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard cancelled, library.error == nil, library.transfer == nil, library.activity.isEmpty,
                  try Data(contentsOf: file) == before, try Data(contentsOf: manifest) == metadata else {
                throw DictationError.message(library.error ?? "Cancellation or preservation check failed.")
            }
            print("PASS: cancelled transfer, cleared busy state and preserved model and metadata.")
            exit(0)
        } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    }
    dispatchMain()
} else if CommandLine.arguments.contains("--test-model-integrity") {
    Task {
        do {
            let catalog = try JSONDecoder().decode(GitTree.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
            guard let entry = catalog.tree.first(where: { $0.path == "models/en-fa.tzf.gz" }), let size = entry.size else {
                throw DictationError.message("The verification catalog is missing en-fa.")
            }
            let existing = ModelLibrary.path(for: "en-fa.tzf.gz")
            let before = try Data(contentsOf: existing)
            let invalid = RemoteModel(name: "en-fa.tzf.gz", sha: String(repeating: "0", count: 40), size: size)
            do {
                _ = try await ModelLibrary.fetch(invalid, revision: catalog.sha)
                throw DictationError.message("Integrity test failed: a wrong hash was accepted.")
            } catch DictationError.message(let message) where message.contains("verification failed") {
                guard try Data(contentsOf: existing) == before else { throw DictationError.message("Integrity test failed: the installed model changed.") }
            }
            _ = try Recognizer(path: existing)
            print("PASS: invalid model hash rejected; installed model preserved and loads successfully.")
            exit(0)
        } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    }
    dispatchMain()
} else if CommandLine.arguments.count >= 3 && ["--transcribe", "--stream-file"].contains(CommandLine.arguments[1]) {
    do {
        let streaming = CommandLine.arguments[1] == "--stream-file"
        let result = try streamFile(URL(fileURLWithPath: CommandLine.arguments[2]), language: CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "en,ru,uk", emitUpdates: streaming)
        if !streaming { print(result) }
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
