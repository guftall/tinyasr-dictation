import Foundation
import Transport

private func chatJSON(_ obj: [String:Any]) -> Data {
  (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}
private func chatFailure(_ response: Response, _ code: Int, _ message: String) {
  response.send(code, chatJSON(["error":["message":message, "type":code >= 500 ? "server_error" : "invalid_request_error"]]))
}

func handleChatAPI(_ method: String, _ uri: String, _ type: String, _ body: Data, _ response: Response) {
  let path = uri.components(separatedBy: "?")[0]
  if method == "GET" && path == "/v1/chat/models" {
    Task { @MainActor in
      let provider = ChatProvider.shared
      guard provider.signedIn else { chatFailure(response, 503, "Sign in with ChatGPT in TinyASR first."); return }
      do {
        try await provider.loadModels()
        response.send(200, chatJSON(["object":"list", "data":provider.models.map {
          ["id":$0.slug, "object":"model", "owned_by":"openai", "name":$0.display_name]
        }]))
      } catch { chatFailure(response, 503, "Could not load ChatGPT models. Check sign-in and connectivity.") }
    }
    return
  }
  guard method == "POST", path == "/v1/chat/completions" else {
    chatFailure(response, 405, "Method not allowed."); return
  }
  let request: LocalChatRequest
  do { request = try LocalChatRequest(body, contentType: type) }
  catch let error as LocalChatRequest.Invalid { chatFailure(response, 400, error.message); return }
  catch { chatFailure(response, 400, "Invalid request."); return }
  Task { @MainActor in
    let provider = ChatProvider.shared
    guard provider.signedIn else { chatFailure(response, 503, "Sign in with ChatGPT in TinyASR first."); return }
    do {
      // Resolve against the current account's catalog before making an inference request.
      try await provider.loadModels()
    } catch { chatFailure(response, 503, "Could not load ChatGPT models."); return }
    guard provider.models.contains(where: { $0.slug == request.model }) else {
      chatFailure(response, 404, "Unknown chat model. Use GET /v1/chat/models."); return
    }
    let id = "chatcmpl-" + UUID().uuidString.lowercased()
    let created = Int(Date().timeIntervalSince1970)
    var started = false
    var text = ""
    func chunk(_ delta: [String:Any], finish: Any = NSNull()) {
      if !started { response.start(200, "text/event-stream"); started = true }
      let obj: [String:Any] = ["id":id, "object":"chat.completion.chunk", "created":created,
        "model":request.model, "choices":[["index":0, "delta":delta, "finish_reason":finish]]]
      response.write(Data("data: ".utf8) + chatJSON(obj) + Data("\n\n".utf8))
    }
    do {
      try await provider.stream(model: request.model, messages: request.messages) { part in
        guard response.connected else { throw ChatError("Client disconnected.") }
        if request.stream {
          if !started { chunk(["role":"assistant"]) }
          chunk(["content":part])
        } else {
          guard text.utf8.count + part.utf8.count <= 8 * 1024 * 1024 else { throw ChatError("Response too large.") }
          text += part
        }
      }
      guard response.connected else { return }
      if request.stream {
        chunk([:], finish:"stop")
        response.write(Data("data: [DONE]\n\n".utf8))
        response.end()
      } else {
        response.send(200, chatJSON(["id":id, "object":"chat.completion", "created":created, "model":request.model,
          "choices":[["index":0, "message":["role":"assistant","content":text], "finish_reason":"stop"]]]))
      }
    } catch {
      guard response.connected else { return }
      if started {
        response.write(Data("data: {\"error\":{\"message\":\"Chat response failed. Check your ChatGPT session and usage.\"}}\n\n".utf8))
        response.end()
      } else { chatFailure(response, 502, "Chat response failed. Check your ChatGPT session and usage.") }
    }
  }
}
