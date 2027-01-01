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
    var committedText: String { render(committed) }
    var text: String { render(committed + partial) }
    private func render(_ words: [ASRWord]) -> String {
        var result = ""
        for word in words {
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
    var committedText: String { transcript.committedText }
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
    private var paused = false
    func setPaused(_ value: Bool) {
        gate.lock()
        paused = value
        gate.unlock()
    }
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
            guard self.accepting, !self.paused,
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

enum InsertionTiming {
    case live, onFinish

    init(bundleIdentifier: String?) {
        self = bundleIdentifier == "app.zen-browser.zen" ? .onFinish : .live
    }

    func shouldInsert(isFinal: Bool) -> Bool {
        self == .live || isFinal
    }
}

// Owns one range, and stops immediately if the user edits or moves the caret.
final class StreamingInsertion {
    let timing: InsertionTiming
    private let originalAppPID: pid_t?
    private let t3Window: AXUIElement?
    private var backgroundPID: pid_t?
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
            throw DictationError.message("Enable TinyASR Dictation in System Settings > Privacy & Security > Accessibility to use shortcuts and stream into T3.")
        }
        guard let element = focusedElement() else {
            throw DictationError.message("Focus a message composer before holding \(DictationKeys.shared.name(.talk)).")
        }
        let value = editorText(element)
        let selection = selectedRange(element)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let frontmost = NSWorkspace.shared.frontmostApplication
        timing = InsertionTiming(bundleIdentifier: frontmost?.bundleIdentifier)
        // ChatGPT exposes a value and range, but its value after paste does not
        // reliably represent the visible composer. Use the keyboard path there.
        let keyboardApps = ["com.openai.chat", "com.openai.codex"]
        let keyboardOnly = keyboardApps.contains(frontmost?.bundleIdentifier ?? "") ||
            keyboardApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        let valid = !keyboardOnly && value != nil && selection != nil && selection!.location >= 0 && selection!.length >= 0 && selection!.location + selection!.length <= (value! as NSString).length
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        guard valid || [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else {
            throw DictationError.message("The focused control is not a text input. Click inside the message composer and hold \(DictationKeys.shared.name(.talk)).")
        }
        readableSelection = valid
        let initialValue = valid ? value! : ""
        let range = valid ? selection! : CFRange(location: 0, length: 0)
        // An embedded editor can belong to a helper process. Compare apps and fields separately.
        originalAppPID = frontmost?.processIdentifier
        if valid, pid == originalAppPID, role == kAXTextAreaRole,
           NSRunningApplication(processIdentifier: pid)?.bundleURL?.lastPathComponent == "T3 Code (Beta).app",
           let window = attribute(element, kAXWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
            t3Window = (window as! AXUIElement)
        } else { t3Window = nil }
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
    private var resumeAfter: TimeInterval = 0
    private var retryScheduled = false
    private var buffered = false
    private var deferredUntil: TimeInterval?
    var onDeferred: (() -> Void)?
    var onDeferredEnd: ((Bool) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    func navigationStarted() {
        if selecting && backgroundPID == nil { interrupt("Navigation interrupted a correction."); return }
        resumeAfter = ProcessInfo.processInfo.systemUptime + 0.25
    }
    private func t3TargetIsCurrent(_ pid: pid_t) -> Bool {
        guard let t3Window, let window = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFEqual(window, t3Window), let owner = attribute(element, kAXWindowAttribute),
              CFEqual(owner, t3Window), (attribute(element, kAXFocusedAttribute) as? Bool) == true else { return false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            guard let current = focusedElement() else { return false }
            return CFEqual(current, element)
        }
        return true
    }

    // Keep an entire correction on one route, even if the user switches back mid-edit.
    private func sendToT3(_ pid: pid_t, key: CGKeyCode, flags: CGEventFlags = [], character: Unicode.Scalar? = nil) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: typingSource, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            if let character {
                let units = Array(String(character).utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(pid)
        }
    }

    private func stillFocused() -> Bool {
        if let backgroundPID { return t3TargetIsCurrent(backgroundPID) }
        guard let focused = focusedElement() else { return false }
        return CFEqual(focused, element)
    }
    private func waitForEditor() -> Bool {
        backgroundPID = nil
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let pid = originalAppPID, let front, (front != pid || deferredUntil != nil), t3TargetIsCurrent(pid) {
            backgroundPID = pid
        }
        let waiting = backgroundPID == nil && (deferredUntil != nil || front != originalAppPID ||
            ProcessInfo.processInfo.systemUptime < resumeAfter || !stillFocused())
        if buffered != waiting {
            buffered = waiting
            onBuffering?(buffered)
        }
        guard waiting else { return false }
        if let completion = finishHandler {
            guard t3Window != nil, onDeferred != nil else {
                interrupt("Return to the original field to retry.")
                return true
            }
            finishHandler = nil
            deferredUntil = ProcessInfo.processInfo.systemUptime + 120
            onDeferred?()
            completion()
        }
        if !retryScheduled {
            retryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.retryScheduled = false
                self?.drain()
            }
        }
        return true
    }
    private func unchanged() -> Bool {
        // The caller has already checked the focused element for this update.
        if !readableSelection { return true }
        guard editorText(element) == expectedValue,
              let range = selectedRange(element) else { return false }
        let expected = expectedSelection
        return range.location == expected.location && range.length == expected.length
    }
    func update(_ text: String, isFinal: Bool = false) {
        guard !stopped, timing.shouldInsert(isFinal: isFinal) else { return }
        pending = text
        drain()
    }
    func finish(_ text: String, completion: @escaping () -> Void) {
        guard !stopped else { completion(); return }
        finishHandler = completion
        update(text, isFinal: true)
    }
    func cancel() {
        guard !stopped else { return }
        stopped = true
        if deferredUntil != nil { onDeferredEnd?(false) }
        releaseShift()
        pending = nil
        finishHandler?()
        finishHandler = nil
    }
    private func interrupt(_ reason: String) {
        onInterruption?(reason)
        cancel()
    }

    // Retry only the original, verified range. Never redirect a partial draft to a new field.
    func retry(_ text: String, completion: @escaping (Bool) -> Void) {
        backgroundPID = nil
        guard readableSelection, stillFocused(), unchanged() else { completion(false); return }
        stopped = false
        inFlight = false
        deferredUntil = nil
        resumeAfter = 0
        onInterruption = nil
        onDeferred = nil
        finish(text) { [weak self] in
            guard let self else { completion(false); return }
            completion(self.inserted == text && editorText(self.element) == self.expectedValue)
        }
    }

    func restore(completion: @escaping (Bool) -> Void) {
        if timing == .onFinish && !hasInserted && !inFlight {
            cancel()
            completion(true)
            return
        }
        guard readableSelection, !stopped else { cancel(); completion(false); return }
        guard hasInserted || inFlight else { cancel(); completion(true); return }
        let original = (originalValue as NSString).substring(with: NSRange(location: originalRange.location, length: originalRange.length))
        onDeferred = nil
        onInterruption = nil
        finish(original) { [weak self] in
            completion(self.map { editorText($0.element) == $0.originalValue } ?? false)
        }
    }
    private func drain() {
        guard !stopped, !inFlight else { return }
        if let deadline = deferredUntil, ProcessInfo.processInfo.systemUptime >= deadline {
            cancel()
            return
        }
        guard let text = pending else {
            if deferredUntil != nil { stopped = true; onDeferredEnd?(true); return }
            if let completion = finishHandler { finishHandler = nil; stopped = true; completion() }
            return
        }
        if text == inserted { pending = nil; drain(); return }
        if retryScheduled && finishHandler == nil { return }
        guard !waitForEditor() else { return }
        pending = nil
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
            selectTail(oldTail, expectedRange: range) { self.paste(replacementText, fullText: text) }
        }
    }
    private func releaseShift() {
        if selecting {
            if backgroundPID == nil { postKey(56, down: false, flags: []) }
            selecting = false
        }
    }
    private func selectTail(_ tail: String, expectedRange: CFRange, completion: @escaping () -> Void) {
        let count = tail.count
        let rtl = readableSelection && inserted.unicodeScalars.contains { (0x0590...0x08FF).contains($0.value) }
        var arrow: CGKeyCode = 123
        var triedOtherDirection = false
        func step(_ remaining: Int) {
            guard !self.stopped, self.stillFocused(), !self.readableSelection || editorText(self.element) == self.expectedValue else {
                self.releaseShift()
                if !self.stopped { self.interrupt("Selection stopped because focus or text changed.") }
                return
            }
            if remaining > 0 {
                if let pid = self.backgroundPID { self.sendToT3(pid, key: arrow, flags: .maskShift) }
                else { sendKey(arrow, flags: .maskShift) }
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
                            if retries == 0, rtl, !triedOtherDirection,
                               actual?.length == 0, actual?.location == self.expectedSelection.location {
                                // Some editors use visual arrows, others use logical direction.
                                triedOtherDirection = true
                                arrow = arrow == 123 ? 124 : 123
                                beginKeys()
                                return
                            }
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
        func beginKeys() {
            selecting = true
            if backgroundPID == nil { postKey(56, down: true, flags: .maskShift) }
            step(count)
        }
        guard rtl, backgroundPID == nil else { beginKeys(); return }
        // A logical UTF-16 range also works across mixed Persian and English runs.
        var range = expectedRange
        if let value = AXValueCreate(.cfRange, &range),
           AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                guard !self.stopped else { return }
                guard self.stillFocused(), editorText(self.element) == self.expectedValue,
                      let actual = selectedRange(self.element) else {
                    self.interrupt("Focus or text changed during a correction.")
                    return
                }
                if actual.location == range.location && actual.length == range.length {
                    completion()
                } else if actual.location == self.expectedSelection.location && actual.length == 0 {
                    beginKeys()
                } else {
                    self.interrupt("The editor selected an unexpected range.")
                }
            }
        } else {
            beginKeys()
        }
    }
    private func paste(_ replacement: String, fullText text: String) {
        guard !stopped else { return }
        guard stillFocused() else { interrupt("Focus changed during a correction."); return }
        let expected = prefix + text + suffix
        if let pid = backgroundPID {
            guard !replacement.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
                interrupt("Background insertion paused for a control character.")
                return
            }
            if replacement.isEmpty { sendToT3(pid, key: 51) }
            else {
                // Chromium drops a combined letter and Persian half-space in one key event.
                for scalar in replacement.unicodeScalars { sendToT3(pid, key: 0, character: scalar) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self.settle(text: text, expected: expected, attempt: 0) }
            return
        }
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
        if !stillFocused() {
            if attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    self.settle(text: text, expected: expected, attempt: attempt + 1)
                }
                return
            }
            guard readableSelection else { interrupt("Could not verify the last paste."); return }
            // The paste was already sent. Verify its result on return before editing again.
            inserted = text
            hasInserted = true
            inFlight = false
            drain()
            return
        }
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

final class DictationKeys: ObservableObject {
    static let shared = DictationKeys()
    enum Role: Int, CaseIterable {
        case talk, lock, second
        var title: String { ["Push to talk", "Toggle hands-free", "Second language"][rawValue] }
    }
    static let defaults = [63, 156, 159]
    // Codes above 127 represent either side of a modifier.
    static let pairs = [156: [56,60], 159: [59,62], 158: [58,61], 155: [55,54]]
    static let masks: [Int: CGEventFlags] = [156:.maskShift,159:.maskControl,158:.maskAlternate,155:.maskCommand,63:.maskSecondaryFn]
    // macOS device-specific modifier bits distinguish left and right.
    static let sides: [Int: UInt64] = [56:2,60:4,59:1,62:0x2000,58:32,61:64,55:8,54:16]
    static let groups: [(String, [Int])] = [
        ("Modifiers", [63,156,159,158,155,56,60,59,62,58,61,55,54]),
        ("Function keys", [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]),
        ("Letters", [0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6]),
        ("Numbers and symbols", [29,18,19,20,21,23,22,26,28,25,50,27,24,33,30,42,41,39,43,47,44,10]),
        ("Editing and navigation", [49,48,36,53,51,117,115,119,116,121,123,124,125,126,114]),
        ("Keypad", [82,83,84,85,86,87,88,89,91,92,65,67,69,71,75,76,78,81])
    ]
    static let names: [Int:String] = {
        let labels: [[String]] = [
            ["Fn","Shift","Control","Option","Command","Left Shift","Right Shift","Left Control","Right Control","Left Option","Right Option","Left Command","Right Command"],
            (1...20).map { "F\($0)" },
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { String($0) },
            "0123456789`-=[]\\;',./§".map { String($0) },
            ["Space","Tab","Return","Escape","Delete","Forward Delete","Home","End","Page Up","Page Down","←","→","↓","↑","Help"],
            ("0123456789.*+".map { String($0) } + ["Clear","/","Enter","−","="]).map { "Keypad " + $0 }
        ]
        return Dictionary(uniqueKeysWithValues: zip(groups.flatMap { $0.1 }, labels.flatMap { $0 }))
    }()
    var onChange: (() -> Void)?
    private let prefs: UserDefaults
    @Published private(set) var codes: [Int]
    init(_ prefs: UserDefaults = .standard) {
        self.prefs = prefs
        let saved = prefs.array(forKey: "dictationKeys") as? [Int] ?? []
        codes = saved.count == 3 && saved.allSatisfy { Self.names[$0] != nil } &&
            Set(saved.flatMap(Self.physical)).count == saved.flatMap(Self.physical).count ? saved : Self.defaults
    }
    static func physical(_ code: Int) -> [Int] { pairs[code] ?? [code] }
    func matches(_ role: Role, _ key: Int) -> Bool { Self.physical(codes[role.rawValue]).contains(key) }
    func isModifier(_ role: Role) -> Bool {
        let code = codes[role.rawValue]
        return Self.masks[code] != nil || Self.sides[code] != nil
    }
    func name(_ role: Role) -> String { Self.names[codes[role.rawValue]]! }
    func assign(_ role: Role, _ key: Int) {
        guard Self.names[key] != nil else { return }
        var next = codes
        let conflicts = Role.allCases.filter { other in other != role && Self.physical(key).contains { matches(other, $0) } }
        guard conflicts.count <= 1 else { return }
        if let other = conflicts.first { next[other.rawValue] = codes[role.rawValue] }
        next[role.rawValue] = key
        save(next)
    }
    func save(_ next: [Int]) {
        codes = next
        prefs.set(next, forKey: "dictationKeys")
        onChange?()
    }
    func held(_ role: Role, _ flags: CGEventFlags, _ down: Set<Int>) -> Bool {
        let code = codes[role.rawValue]
        // Arrow and function keys also carry maskSecondaryFn.
        if code == 63 { return down.contains(code) }
        if let mask = Self.masks[code] { return flags.contains(mask) }
        if let bit = Self.sides[code] { return flags.rawValue & bit != 0 }
        return down.contains(code)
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
        guard active else { return nil }
        if !down { return locked ? finish() : nil }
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
    private var capturedKeys = Set<Int>()
    private var heldHelpers = Set<Int>()
    private var consumedHelpers = Set<Int>()
    private let keys: DictationKeys
    private var capturedMouse: Int64?
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        keys = preferences === UserDefaults.standard ? .shared : DictationKeys(preferences)
    }

    private func updateTrigger(_ flags: CGEventFlags) {
        let pressed = !capturedKeys.isEmpty || capturedMouse != nil
        if pressed && !gesture.down { alternate = keys.held(.second, flags, heldHelpers) }
        guard let action = gesture.fn(pressed, shift: keys.held(.lock, flags, heldHelpers)) else { return }
        if action == .start && isRecording?() == true { onAction?(gesture.finish()) }
        else { onAction?(action) }
    }

    private(set) var alternate = false
    var locked: Bool { gesture.locked }
    var onAction: ((FnGesture.Action) -> Void)?
    var isRecording: (() -> Bool)?
    func clearGesture() { _ = gesture.finish() }
    var onNavigation: (() -> Void)?
    var enabled: Bool { tap != nil }
    func start() -> Bool {
        if tap != nil { return true }
        let events: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown,
                                     .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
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
            capturedKeys.removeAll(); heldHelpers.removeAll(); consumedHelpers.removeAll()
            capturedMouse = nil
            gesture = FnGesture()
            onAction?(.finish)
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard event.getIntegerValueField(.eventSourceUserData) != syntheticEventTag else {
            return Unmanaged.passUnretained(event)
        }
        if type == .otherMouseDown || type == .otherMouseUp || type == .otherMouseDragged {
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if type == .otherMouseDown && capturedMouse == nil {
                let configured = preferences.object(forKey: "dictationMouseButton") as? Int ?? 4
                guard button >= 3, button == configured, preferences.bool(forKey: "mouseForwardAsFn") else {
                    return Unmanaged.passUnretained(event)
                }
                capturedMouse = button
                updateTrigger(event.flags)
            }
            // Pair the release with its original press even if preferences changed.
            guard capturedMouse == button else { return Unmanaged.passUnretained(event) }
            if type == .otherMouseUp {
                capturedMouse = nil
                updateTrigger(event.flags)
            }
            return nil
        }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .flagsChanged || type == .keyDown || type == .keyUp {
            let modifier = type == .flagsChanged
            let pressed: Bool
            if modifier {
                if key == 63 { pressed = event.flags.contains(.maskSecondaryFn) }
                else if let bit = DictationKeys.sides[key], let pair = DictationKeys.pairs.first(where: { $0.value.contains(key) }) {
                    let sideBits = pair.value.reduce(UInt64(0)) { $0 | DictationKeys.sides[$1]! }
                    pressed = event.flags.rawValue & sideBits == 0 ? event.flags.contains(DictationKeys.masks[pair.key]!) : event.flags.rawValue & bit != 0
                } else { return Unmanaged.passUnretained(event) }
            } else { pressed = type == .keyDown }
            let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !pressed {
                heldHelpers.remove(key)
                if consumedHelpers.remove(key) != nil { return nil }
                if capturedKeys.remove(key) != nil {
                    updateTrigger(event.flags)
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
            if consumedHelpers.contains(key) || capturedKeys.contains(key) { return nil }
            if !repeated && keys.matches(.talk, key) {
                capturedKeys.insert(key)
                updateTrigger(event.flags)
                return nil
            }
            let lock = keys.matches(.lock, key)
            if !repeated && (lock || keys.matches(.second, key)) {
                if !modifier || key == 63 { heldHelpers.insert(key) }
                if gesture.down {
                    if lock {
                        if let action = gesture.shiftPressed() { onAction?(action) }
                    } else { alternate = true }
                    if !modifier { consumedHelpers.insert(key); return nil }
                } else if lock && modifier {
                    var navigation: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
                    if let pair = DictationKeys.pairs.first(where: { $0.value.contains(key) }) {
                        navigation.remove(DictationKeys.masks[pair.key]!)
                    }
                    if event.flags.intersection(navigation).isEmpty, let action = gesture.shiftPressed() { onAction?(action) }
                }
            }
        }
        if type == .keyDown {
            // Wait for the full shortcut before treating a modifier as typing.
            if (event.flags.contains(.maskCommand) && [48, 50].contains(key)) ||
               (event.flags.contains(.maskControl) && [123, 124, 125, 126].contains(key)) {
                onNavigation?()
                return Unmanaged.passUnretained(event)
            }
            if gesture.active || isRecording?() == true {
                clearGesture()
                onAction?(.passThrough)
            }
        } else if type == .leftMouseDown || type == .rightMouseDown {
            onNavigation?()
        }
        return Unmanaged.passUnretained(event)
    }
    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    @MainActor private lazy var chat = ChatWindowController()
    private let library = ModelLibrary()
    private var window: NSWindow?
    private var item: NSStatusItem!
    private let shortcut = FnShortcut()
    private let indicator = RecordingIndicator()
    private let transcriptOverlay = TranscriptOverlay()
    private let controls = RecordingControls()
    private var alternateEngine: Recognizer?
    private var preloadGeneration = 0
    private var useAlternate = false
    private var sessionLanguage = ""
    private var destinationName = ""
    private var matcher = DictionaryMatcher([])
    private var recoveryTarget: StreamingInsertion?
    private var cancelled = false
    private var previousTranscript = ""
    private var microphone: Microphone?
    private var seekingField = false
    private var insertion: StreamingInsertion?
    private var deferredInsertion: StreamingInsertion?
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
    private var buffering = false
    private var insertionFailure: String?
    private var permissionTimer: Timer?
    private var limitTimer: Timer?
    private let toggleItem = NSMenuItem(title: "Start streaming (hold \(DictationKeys.shared.name(.talk)))", action: #selector(toggle), keyEquivalent: "")
    private let statusItem = NSMenuItem(title: "Loading model…", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        DictationKeys.shared.onChange = { [weak self] in self?.readyStatus() }
        UserDefaults.standard.register(defaults: ["beamWidth": 4, "holdDelay": 0.15, "recordingLimit": 600.0])
        configureMainMenu()
        library.tools.prune()
        library.onAlternate = { [weak self] in self?.preloadAlternate() }
        controls.pause = { [weak self] in
            guard let self, let mic = self.microphone else { return }
            self.controls.paused.toggle()
            mic.setPaused(self.controls.paused)
            self.listeningStatus()
        }
        controls.finish = { [weak self] in self?.fnChanged(.finish) }
        controls.cancel = { [weak self] in
            self?.cancelled = true
            self?.fnChanged(.finish)
        }
        controls.copy = { [weak self] in self?.copyTranscript(); self?.dismissRecovery() }
        controls.dismiss = { [weak self] in self?.dismissRecovery() }
        controls.retry = { [weak self] in self?.retryTranscript() }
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
        let chatItem = NSMenuItem(title: "Open ChatGPT Chat…", action: #selector(openChat), keyEquivalent: "")
        chatItem.target = self
        menu.addItem(chatItem)
        let draftItem = NSMenuItem(title: "Use last transcript in chat…", action: #selector(chatWithTranscript), keyEquivalent: "")
        draftItem.target = self
        menu.addItem(draftItem)
        menu.addItem(.separator())
        for (title, action) in [("Copy last transcript", #selector(copyTranscript)), ("Enable shortcuts and streaming…", #selector(requestAccessibility))] {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit TinyASR Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        shortcut.isRecording = { [weak self] in self?.desiredRecording == true }
        shortcut.onAction = { [weak self] action in self?.fnChanged(action) }
        shortcut.onNavigation = { [weak self] in
            guard let self, !self.controls.containsMouse else { return }
            self.seekingField = false
            self.insertion?.navigationStarted()
        }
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
                    self.library.api.engines = { [weak owner = self] in (owner?.recognizer, owner?.alternateEngine) }
                    if UserDefaults.standard.bool(forKey: "apiEnabled") { self.library.api.setEnabled(true) }
                    self.preloadAlternate()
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
    func applicationWillTerminate(_ notification: Notification) { library.api.stop(); microphone?.stop() }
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
    @MainActor @objc private func openChat() { chat.open() }
    @MainActor @objc private func chatWithTranscript() {
        guard !lastTranscript.isEmpty else { return }
        chat.open(draft: lastTranscript)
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
                    self.preloadAlternate()
                case .failure(let error): completion(.failure(error))
                }
                self.toggleItem.isEnabled = true
                self.readyStatus()
            }
        }
    }
    private func preloadAlternate() {
        preloadGeneration += 1
        let generation = preloadGeneration
        let name = library.alternate
        alternateEngine = nil
        library.alternateLanguages = []
        guard !name.isEmpty else { library.alternateStatus = "Shortcut disabled."; return }
        guard (library.models + library.imported).contains(where: { $0.name == name && library.installed($0) }) else {
            library.alternateStatus = "Choose an installed model or download English · Persian in Models."
            return
        }
        library.alternateStatus = "Loading shortcut model…"
        let existing = name == library.selected ? recognizer : nil
        worker.async {
            let engine = existing ?? (try? Recognizer(path: ModelLibrary.path(for: name)))
            DispatchQueue.main.async {
                guard self.preloadGeneration == generation else { return }
                guard let engine else { self.library.alternateStatus = "Could not load shortcut model."; return }
                self.alternateEngine = engine
                let languages = engine.languages
                if !languages.contains(self.library.alternateLanguage) { self.library.alternateLanguage = "" }
                self.library.alternateLanguages = languages
                self.library.alternateStatus = "Ready · model loaded in memory"
                self.writeRuntimeStatus()
            }
        }
    }

    private func dismissRecovery() {
        recoveryTarget = nil
        controls.hide()
    }

    private func retryTranscript() {
        guard let target = recoveryTarget, !finishing else { return }
        finishing = true
        controls.hide()
        target.retry(lastTranscript) { [weak self] success in
            guard let self else { return }
            self.finishing = false
            if success { self.dismissRecovery(); self.readyStatus() }
            else { self.controls.recover("Focus the unchanged original draft and retry, or copy the transcript.") }
        }
    }

    private func readyStatus() {
        guard toggleItem.isEnabled, microphone == nil, !starting, !finishing else { return }
        toggleItem.title = "Start streaming (hold \(DictationKeys.shared.name(.talk)))"
        statusItem.title = shortcut.enabled ? "Ready · hold \(DictationKeys.shared.name(.talk)) to stream" : "Enable Accessibility in ASR menu"
        writeRuntimeStatus()
    }
    private func writeRuntimeStatus() {
        library.runtimeStatus = statusItem.title
        library.engineBusy = microphone != nil || starting || finishing || !toggleItem.isEnabled
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TinyASR Dictation")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state: [String: Any] = ["alternateReady": alternateEngine != nil, "accessibility": AXIsProcessTrusted(), "fnShortcut": shortcut.enabled,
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
        if !withFn { useAlternate = false }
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
            let originalApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let test = library.testPageVisible && window?.isKeyWindow == true
            DispatchQueue.main.asyncAfter(deadline: .now() + UserDefaults.standard.double(forKey: "holdDelay")) {
                guard generation == self.holdGeneration else { return }
                self.useAlternate = self.shortcut.alternate && !self.library.alternate.isEmpty
                if self.useAlternate && self.alternateEngine == nil {
                    self.shortcut.clearGesture()
                    self.showError("The second language shortcut needs a ready model in Dictation → Second language.")
                    return
                }
                if test {
                    if self.library.testPageVisible && self.window?.isKeyWindow == true { self.startTest(withFn: true) }
                    if !self.desiredRecording { self.shortcut.clearGesture() }
                    return
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == originalApp else {
                    self.shortcut.clearGesture()
                    return
                }
                self.desiredRecording = true
                self.begin()
            }
        }
    }
    private func listeningStatus() {
        controls.locked = shortcut.locked
        let inputMode = insertion?.timing == .onFinish ? "Listening · inserts when finished" : "Streaming into input"
        let mode = library.testing ? "Listening" : insertionFailure != nil ? "Recording to clipboard" :
            (buffering ? "Recording · return to original field" : inputMode)
        let hint = shortcut.locked ? "press any key to finish" :
            (library.testing && !testingWithFn ? "click Stop to finish" : "release to finish")
        statusItem.title = controls.paused ? "Paused · hover at the notch to resume" : "\(mode) · \(hint)"
        writeRuntimeStatus()
    }
    @objc func toggle() {
        if library.testing { stopTest(); return }
        useAlternate = false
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
                self.statusItem.title = granted ? "Microphone enabled · focus T3 and hold \(DictationKeys.shared.name(.talk))" : "Enable Microphone access in System Settings"
            } }
        default:
            desiredRecording = false
            showError("Enable TinyASR Dictation in System Settings > Privacy & Security > Microphone.")
        }
    }
    private func attachEditor(_ insertion: StreamingInsertion) {
        self.insertion = insertion
        insertion.onDeferred = { [weak self, weak insertion] in
            self?.deferredInsertion = insertion
            self?.insertionFailure = "Transcript copied · waiting for the original T3 draft"
        }
        insertion.onDeferredEnd = { [weak self, weak insertion] delivered in
            guard let self, self.deferredInsertion === insertion else { return }
            self.deferredInsertion = nil
            if !delivered && !self.starting {
                self.recoveryTarget = insertion
                self.controls.recover("T3 could not receive the final text. Return to the original draft and retry.")
            }
            self.statusItem.title = delivered ? "Ready · T3 draft updated" : "T3 draft unchanged · transcript copied"
            self.writeRuntimeStatus()
        }
        insertion.onBuffering = { [weak self] waiting in
            guard let self, self.microphone != nil else { return }
            self.buffering = waiting
            self.listeningStatus()
        }
        insertion.onInterruption = { [weak self] reason in
            guard let self else { return }
            self.insertionFailure = reason
            if self.microphone != nil {
                self.controls.warn()
                self.listeningStatus()
            }
        }
    }

    // Some editors publish their Accessibility tree after the first focus query.
    // Keep audio running, but never follow navigation to a different destination.
    private func retryField(_ target: pid_t, id: UUID, remaining: Int = 8) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.recordingID == id, self.microphone != nil,
                  self.seekingField, self.desiredRecording,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target else { return }
            if let editor = try? StreamingInsertion() {
                self.seekingField = false
                self.attachEditor(editor)
                self.insertionFailure = nil
                self.listeningStatus()
                if !self.lastTranscript.isEmpty { editor.update(self.lastTranscript) }
            } else if remaining > 1 {
                self.retryField(target, id: id, remaining: remaining - 1)
            } else {
                self.seekingField = false
                self.controls.warn()
            }
        }
    }

    private func startRecording(test: Bool = false) {
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        do {
            dismissRecovery()
            cancelled = false
            previousTranscript = lastTranscript
            insertionFailure = nil
            buffering = false
            insertion = nil
            seekingField = !test
            if !test { insertionFailure = "No text field detected · transcript copied" }
            if !test, let target {
                let app = AXUIElementCreateApplication(target)
                if (attribute(app, "AXManualAccessibility") as? Bool) == false {
                    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                }
                if let editor = try? StreamingInsertion() {
                    attachEditor(editor)
                    seekingField = false
                    insertionFailure = nil
                }
            }
            let microphone = Microphone()
            let format = microphone.format
            guard format.sampleRate > 0 else { throw DictationError.message("No microphone input is available.") }
            starting = true
            if test {
                statusItem.title = "Starting microphone…"
                writeRuntimeStatus()
            }
            deferredInsertion?.cancel()
            deferredInsertion = nil
            let id = UUID()
            recordingID = id
            guard let engine = useAlternate ? alternateEngine : recognizer else {
                starting = false
                throw DictationError.message("The shortcut model is unavailable.")
            }
            let selectedLanguage = useAlternate ? library.alternateLanguage : library.language
            let destination = target.flatMap { NSRunningApplication(processIdentifier: $0) }
            destinationName = destination?.localizedName ?? "Dictation"
            sessionLanguage = selectedLanguage
            library.activeTestLanguage = selectedLanguage.isEmpty ? "Automatic" : selectedLanguage.uppercased()
            library.activeTestModel = useAlternate ? (library.models + library.imported).first(where: { $0.name == library.alternate }).map(library.title) ?? library.alternate : library.selectedTitle
            let dictionary = DictionaryMatcher(library.tools.rules)
            matcher = dictionary
            worker.async {
                let result = Result { try RecognitionStream(recognizer: engine, language: selectedLanguage, format: format) }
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
                                        let raw = try stream.push(buffer) { level in
                                            DispatchQueue.main.async {
                                                guard self.recordingID == id, self.microphone != nil else { return }
                                                self.indicator.append(level)
                                            }
                                        }
                                        let text = dictionary.apply(raw)
                                        DispatchQueue.main.async {
                                            guard self.recordingID == id, !self.cancelled else { return }
                                            self.transcriptOverlay.update(text, away: self.buffering || self.insertionFailure != nil ||
                                                NSWorkspace.shared.frontmostApplication?.processIdentifier != target)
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
                            if !test { self.lastTranscript = "" }
                            self.controls.start(app: destination, language: selectedLanguage)
                            if self.seekingField, let target { self.retryField(target, id: id) }
                            self.transcriptOverlay.start()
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
        controls.hide()
        transcriptOverlay.hide()
        indicator.hide()
        microphone.stop()
        limitTimer?.invalidate()
        limitTimer = nil
        finishing = true
        item.button?.title = "ASR…"
        statusItem.title = "Finishing current phrase…"
        writeRuntimeStatus()
        let id = recordingID
        let dictionary = matcher
        worker.async {
            let result = Result { dictionary.apply(try stream.finish()) }
            DispatchQueue.main.async {
                guard self.recordingID == id else { return }
                if self.cancelled {
                    self.lastTranscript = self.previousTranscript
                    if self.library.testing { self.library.applyTestText(""); self.finishCancellation(true) }
                    else if let editor = self.insertion { editor.restore { self.finishCancellation($0) } }
                    else { self.finishCancellation(true) }
                    return
                }
                switch result {
                case .success(let text):
                    if self.library.testing {
                        self.library.applyTestText(text)
                        self.finished()
                        return
                    }
                    self.lastTranscript = text
                    if let editor = self.insertion { editor.finish(text) { self.finished() } }
                    else { self.finished() }
                case .failure(let error): self.insertion?.cancel(); self.lastTranscript = ""; self.finished(); self.showError(error.localizedDescription)
                }
            }
        }
    }
    private func finishCancellation(_ restored: Bool) {
        finishing = false
        library.testing = false
        insertion = nil
        item.button?.title = "ASR"
        toggleItem.title = "Start streaming (hold \(DictationKeys.shared.name(.talk)))"
        statusItem.title = restored ? "Recording cancelled" : "Cancelled · review the partial text in your draft"
        writeRuntimeStatus()
    }
    private func finished() {
        let test = library.testing
        if test { library.testing = false }
        else if !lastTranscript.isEmpty {
            copyTranscript()
            library.tools.save(lastTranscript, language: sessionLanguage, app: destinationName)
            if insertionFailure != nil && deferredInsertion == nil {
                recoveryTarget = insertion
                controls.recover(insertion == nil ? "No text field detected. Paste the transcript with ⌘V." : "Live insertion stopped. The transcript is on your clipboard.", canRetry: insertion != nil)
            }
        }
        finishing = false
        insertion = nil
        item.button?.title = "ASR"
        toggleItem.title = "Start streaming (hold \(DictationKeys.shared.name(.talk)))"
        if test {
            statusItem.title = library.testTranscript.isEmpty ? "No speech detected · try again" : "Test complete"
            writeRuntimeStatus()
            return
        }
        if lastTranscript.isEmpty { insertionFailure = nil }
        statusItem.title = insertionFailure ?? (lastTranscript.isEmpty ? "No speech detected · hold \(DictationKeys.shared.name(.talk)) to retry" : "Ready · transcript also copied")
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

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--test-api",
   let port = Int(CommandLine.arguments[2]), let key = ProcessInfo.processInfo.environment["TINYASR_TEST_KEY"], key.count >= 32 {
    let library = ModelLibrary()
    library.api.port = port
    let primary = try Recognizer()
    library.api.engines = { (primary, nil) }
    try library.api.launch(secret: key)
    library.api.stop()
    try library.api.launch(secret: key)
    withExtendedLifetime(library) { RunLoop.main.run() }
} else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--validate-model" {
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
} else if CommandLine.arguments.contains("--test-tools") {
    _ = NSApplication.shared
    let suite = "TinyASR-tools-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let store = DictationTools(defaults: defaults, directory: directory)
    let file = directory.appendingPathComponent("history.json")
    store.save("private", language: "", app: "Test")
    precondition(!FileManager.default.fileExists(atPath: file.path))
    store.retention = 1
    store.save("old", language: "en", app: "Editor", now: Date().addingTimeInterval(-90000))
    store.save("سلام", language: "fa", app: "Editor")
    precondition(store.history.map(\.text) == ["سلام"])
    let mode = try! FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as! NSNumber
    precondition(mode.intValue == 0o600)
    store.rules = [("tiny", "small"), ("tiny asr", "TinyASR"), ("می خواهم", "می‌خواهم"), ("small", "little")].map {
        DictionaryRule(id: UUID(), heard: $0.0, replacement: $0.1)
    }
    let reopened = DictationTools(defaults: defaults, directory: directory)
    precondition(reopened.history.map(\.text) == ["سلام"])
    let matcher = DictionaryMatcher(reopened.rules)
    precondition(matcher.apply("Tiny ASR, tiny tinyish می خواهم") == "TinyASR, small tinyish می‌خواهم")
    reopened.remove(reopened.history[0].id)
    precondition(!FileManager.default.fileExists(atPath: file.path))
    reopened.save("test", language: "en", app: "Editor")
    reopened.retention = 0
    precondition(reopened.history.isEmpty && !FileManager.default.fileExists(atPath: file.path))
    print("PASS: history opt-in, expiry, private file, persistence, deletion, English and Persian dictionary")
    let controls = RecordingControls()
    let focus = NSWorkspace.shared.frontmostApplication?.processIdentifier
    controls.start(app: NSWorkspace.shared.frontmostApplication, language: "fa")
    controls.warn()
    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    precondition(controls.visible && controls.warning)
    controls.recover("Test recovery")
    precondition(controls.visible && controls.recovering)
    controls.hide()
    precondition(!controls.visible && NSWorkspace.shared.frontmostApplication?.processIdentifier == focus)
    print("PASS: recording controls and recovery panel preserve focus")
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
    let mouseSuite = "TinyASR-mouse-" + UUID().uuidString
    let mousePrefs = UserDefaults(suiteName: mouseSuite)!
    defer { mousePrefs.removePersistentDomain(forName: mouseSuite) }
    let shortcut = FnShortcut(preferences: mousePrefs)
    var actions: [FnGesture.Action] = []
    shortcut.onAction = { actions.append($0) }
    func simulate(_ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags = [], synthetic: Bool = false, repeatKey: Bool = false) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
        event.flags = flags
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag) }
        if repeatKey { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return shortcut.handle(type, event) == nil
    }
    func mouse(_ type: CGEventType, _ number: Int64 = 4, _ flags: CGEventFlags = []) -> Bool {
        let event = CGEvent(source: nil)!
        event.type = type
        event.flags = flags
        event.setIntegerValueField(.mouseEventButtonNumber, value: number)
        return shortcut.handle(type, event) == nil
    }
    precondition(!mouse(.otherMouseDown) && !mouse(.otherMouseUp))
    mousePrefs.set(true, forKey: "mouseForwardAsFn")
    precondition(!mouse(.otherMouseDown, 3) && !mouse(.otherMouseUp, 3) && !mouse(.otherMouseDown, 2))
    precondition(mouse(.otherMouseDown, 4, .maskControl) && shortcut.alternate)
    precondition(mouse(.otherMouseDragged) && !mouse(.otherMouseUp, 3))
    precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
    precondition(mouse(.otherMouseUp) && actions == [.start])
    precondition(simulate(.flagsChanged, 63) && actions == [.start, .finish])
    actions.removeAll()
    precondition(mouse(.otherMouseDown) && !shortcut.alternate)
    precondition(!simulate(.flagsChanged, 56, .maskShift))
    precondition(mouse(.otherMouseUp) && shortcut.locked)
    precondition(mouse(.otherMouseDown) && mouse(.otherMouseUp))
    precondition(actions == [.start, .lockChanged, .finish])
    actions.removeAll()
    mousePrefs.set(5, forKey: "dictationMouseButton")
    precondition(!mouse(.otherMouseDown))
    precondition(mouse(.otherMouseDown, 5, [.maskShift, .maskControl]) && shortcut.alternate && shortcut.locked)
    mousePrefs.set(false, forKey: "mouseForwardAsFn")
    precondition(mouse(.otherMouseUp, 5))
    precondition(simulate(.flagsChanged, 63, .maskSecondaryFn) && simulate(.flagsChanged, 63))
    precondition(actions == [.start, .finish])
    actions.removeAll()
    print("PASS: Forward hold, lock, Control, overlapping Fn, remapping and pass-through")
    precondition(simulate(.flagsChanged, 63, [.maskControl, .maskSecondaryFn]))
    precondition(shortcut.alternate)
    precondition(simulate(.flagsChanged, 63))
    for control: CGKeyCode in [59, 62] {
        precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
        precondition(!shortcut.alternate)
        precondition(!simulate(.flagsChanged, control, [.maskControl, .maskSecondaryFn]))
        precondition(shortcut.alternate)
        precondition(simulate(.flagsChanged, 63))
    }
    precondition(simulate(.flagsChanged, 63, [.maskAlternate, .maskSecondaryFn]))
    precondition(!shortcut.alternate)
    precondition(simulate(.flagsChanged, 63))
    actions.removeAll()
    print("PASS: Control + Fn selects the alternate model for one gesture")
    for shift: CGKeyCode in [56, 60] {
        precondition(simulate(.flagsChanged, 63, [.maskShift, .maskSecondaryFn]))
        precondition(simulate(.flagsChanged, 63, .maskShift))
        precondition(!simulate(.flagsChanged, shift))
        precondition(!simulate(.flagsChanged, shift, .maskShift, synthetic: true))
        precondition(shortcut.locked && actions == [.start])
        precondition(!simulate(.flagsChanged, shift, .maskShift))
        precondition(!simulate(.flagsChanged, shift))
        precondition(!shortcut.locked && actions == [.start, .finish])
        actions.removeAll()
    }
    print("PASS: either Shift finishes hands-free recording after Fn release")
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
    precondition(simulate(.flagsChanged, 63, [.maskShift, .maskSecondaryFn]))
    precondition(simulate(.flagsChanged, 63))
    precondition(!simulate(.flagsChanged, 55, .maskCommand))
    precondition(!simulate(.keyDown, 48, .maskCommand))
    precondition(!simulate(.flagsChanged, 56, [.maskCommand, .maskShift]))
    precondition(!simulate(.keyDown, 48, [.maskCommand, .maskShift]))
    precondition(!simulate(.keyDown, 50, .maskCommand))
    precondition(!simulate(.keyDown, 124, .maskControl))
    precondition(!simulate(.leftMouseDown, 0))
    precondition(shortcut.locked && actions == [.start])
    precondition(simulate(.flagsChanged, 63, .maskSecondaryFn))
    precondition(simulate(.flagsChanged, 63))
    precondition(actions == [.start, .finish])
    print("PASS: app, window and Space navigation preserve hands-free recording")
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
    let bindings = DictationKeys(mousePrefs)
    precondition(DictationKeys.groups.flatMap { $0.1 }.count == DictationKeys.names.count)
    bindings.assign(.talk, 61)
    bindings.assign(.lock, 0)
    bindings.assign(.second, 155)
    let custom = FnShortcut(preferences: mousePrefs)
    custom.onAction = { actions.append($0) }
    func send(_ type: CGEventType, _ code: CGKeyCode, _ flags: CGEventFlags = [], repeated: Bool = false) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: type != .keyUp)!
        event.flags = flags
        if repeated { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return custom.handle(type, event) == nil
    }
    actions.removeAll()
    precondition(!send(.flagsChanged, 63, .maskSecondaryFn) && !send(.flagsChanged, 63))
    precondition(!send(.flagsChanged, 58, .maskAlternate) && !send(.flagsChanged, 58))
    precondition(send(.flagsChanged, 61, [.maskAlternate,.maskCommand]) && custom.alternate)
    precondition(send(.keyDown, 0) && send(.keyDown, 0, repeated: true) && send(.keyUp, 0))
    precondition(send(.flagsChanged, 61) && custom.locked)
    precondition(!send(.keyDown, 49) && actions == [.start,.lockChanged,.passThrough])
    bindings.assign(.talk, 122)
    bindings.assign(.lock, 155)
    precondition(DictationKeys(mousePrefs).codes == [122,155,0])
    let functionKey = FnShortcut(preferences: mousePrefs)
    actions.removeAll()
    functionKey.onAction = { actions.append($0) }
    let f1 = CGEvent(keyboardEventSource: nil, virtualKey: 122, keyDown: true)!
    f1.flags = [.maskCommand,.maskSecondaryFn]
    precondition(functionKey.handle(.keyDown, f1) == nil && functionKey.locked)
    precondition(functionKey.handle(.keyUp, f1) == nil && actions == [.start])
    bindings.assign(.lock, 63)
    let fnLock = FnShortcut(preferences: mousePrefs)
    precondition(fnLock.handle(.keyDown, f1) == nil && !fnLock.locked)
    precondition(fnLock.handle(.keyUp, f1) == nil)
    let globe = CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true)!
    globe.flags = .maskSecondaryFn
    _ = fnLock.handle(.flagsChanged, globe)
    precondition(fnLock.handle(.keyDown, f1) == nil && fnLock.locked)
    print("PASS: saved custom keys, swaps, sided modifiers, repeat suppression, function keys and forwarding")
} else if CommandLine.arguments.contains("--test-composer") {
    _ = NSApplication.shared
    let isFinalByUpdate: [Bool] = [false, false, true]
    let zen: InsertionTiming = InsertionTiming(bundleIdentifier: "app.zen-browser.zen")
    precondition(isFinalByUpdate.map(zen.shouldInsert(isFinal:)) == [false, false, true])
    let liveTargets: [String?] = ["com.openai.codex", "org.mozilla.firefox", "", nil]
    for bundleIdentifier in liveTargets {
        let timing: InsertionTiming = InsertionTiming(bundleIdentifier: bundleIdentifier)
        precondition(isFinalByUpdate.map(timing.shouldInsert(isFinal:)) == [true, true, true],
                     "Expected live insertion for \(String(describing: bundleIdentifier))")
    }
    print("PASS: Zen defers insertion until release and other targets retain live insertion.")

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
