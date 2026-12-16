import AppKit
import SwiftUI

@MainActor final class ChatSession: ObservableObject {
    let provider = ChatProvider.shared
    @Published var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published var model = ""
    @Published var running = false
    @Published var error: String?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    func reset() {
        generation = UUID()
        task?.cancel(); task = nil
        running = false; messages = []; draft = ""; error = nil
    }
    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !model.isEmpty, !running else { return }
        draft = ""; error = nil
        messages.append(ChatMessage(role: "user", text: text))
        let input = messages
        messages.append(ChatMessage(role: "assistant", text: ""))
        let id = generation
        running = true
        task = Task { [self] in
            do {
                try await provider.stream(model: model, messages: input) { [weak self] chunk in
                    guard let self, self.generation == id, !self.messages.isEmpty else { return }
                    self.messages[self.messages.count - 1].text += chunk
                }
            } catch {
                if generation == id {
                    self.error = error is CancellationError ? "Stopped." : error.localizedDescription
                }
            }
            if generation == id {
                if messages.last?.role == "assistant", messages.last?.text.isEmpty == true { messages.removeLast() }
                running = false; task = nil
            }
        }
    }
    func stop() { task?.cancel() }
    func signOut() async { reset(); model = ""; await provider.signOut() }
    func prepareModels() async {
        do {
            error = nil
            try await provider.loadModels()
            if !provider.models.contains(where: { $0.slug == model }) { model = provider.models[0].slug }
        } catch { self.error = error.localizedDescription }
    }
}

struct ChatView: View {
    @ObservedObject var session: ChatSession
    @ObservedObject var provider: ChatProvider
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("ChatGPT").font(.title2.bold())
                Spacer()
                if provider.signedIn {
                    Button("Sign out") { Task { await session.signOut() } }.disabled(provider.busy)
                } else {
                    Button("Continue with ChatGPT") {
                        Task {
                            await provider.signIn()
                            if provider.signedIn { await session.prepareModels() }
                        }
                    }.disabled(provider.busy)
                }
            }
            Text("Chat sends your messages to OpenAI using your ChatGPT plan. Dictation stays local until you explicitly send text here.")
                .font(.caption).foregroundColor(.secondary)
            if provider.signedIn {
                if provider.models.isEmpty {
                    Button("Retry loading models") { Task { await session.prepareModels() } }
                }
                HStack {
                    Picker("Model", selection: $session.model) {
                        ForEach(provider.models) { Text($0.display_name).tag($0.slug) }
                    }.disabled(session.running)
                    Spacer()
                    Button("New chat") { session.reset() }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(session.messages) { message in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(message.role == "user" ? "You" : "ChatGPT").font(.caption.bold()).foregroundColor(.secondary)
                                    Text(message.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }.id(message.id)
                            }
                        }.padding(8)
                    }.onChange(of: session.messages.last?.text) { _ in
                        if let id = session.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
                TextEditor(text: $session.draft).font(.body).frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                HStack {
                    Spacer()
                    if session.running { Button("Stop") { session.stop() } }
                    else { Button("Send") { session.send() }.disabled(session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.model.isEmpty) }
                }
            } else { Spacer() }
            if let error = session.error ?? provider.error {
                Text(error).font(.caption).foregroundColor(.red)
                Button("Dismiss message") { session.error = nil; provider.error = nil }
            }
        }.padding(18).frame(minWidth: 480, minHeight: 420)
        .task { if provider.signedIn { await session.prepareModels() } }
    }
}

@MainActor final class ChatWindowController {
    private let session = ChatSession()
    private var window: NSWindow?
    func open(draft: String? = nil) {
        if let draft { session.draft = draft }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "TinyASR Chat"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ChatView(session: session, provider: session.provider))
            w.center(); window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
