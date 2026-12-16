import Foundation
import CoreFoundation

struct LocalChatRequest {
  struct Invalid: Error { let message: String }
  let model: String
  let messages: [ChatMessage]
  let stream: Bool
  init(_ data: Data, contentType: String) throws {
    guard contentType.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json",
      data.count <= 1024 * 1024,
      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
      Set(obj.keys).isSubset(of: ["model", "messages", "stream"]),
      let model = obj["model"] as? String, !model.isEmpty, model.count <= 200,
      let raw = obj["messages"] as? [[String:Any]], !raw.isEmpty, raw.count <= 100
    else { throw Invalid(message: "Expected JSON with model, messages and optional stream. Tools and other options are unsupported.") }
    if let value = obj["stream"] {
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
        throw Invalid(message: "stream must be a boolean.")
      }
    }
    var messages: [ChatMessage] = []
    for item in raw {
      guard Set(item.keys) == Set(["role", "content"]),
        let role = item["role"] as? String, ["system", "user", "assistant"].contains(role),
        let content = item["content"] as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw Invalid(message: "Each message needs a supported role and nonempty text content.") }
      messages.append(ChatMessage(role: role, text: content))
    }
    self.model = model; self.messages = messages; self.stream = obj["stream"] as? Bool ?? false
  }
}
