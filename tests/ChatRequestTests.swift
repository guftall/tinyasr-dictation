import Foundation
@main struct ChatRequestTests {
  static func main() throws {
    func parse(_ json: String) throws -> LocalChatRequest {
      try LocalChatRequest(Data(json.utf8), contentType:"application/json")
    }
    let valid = try parse(#"{"model":"test","messages":[{"role":"system","content":"rules"},{"role":"user","content":"hello"},{"role":"assistant","content":"hi"}],"stream":true}"#)
    precondition(valid.stream && valid.messages.count == 3)
    let invalid = [
      #"{"model":"test","messages":[]}"#,
      #"{"model":"test","messages":[{"role":"tool","content":"x"}]}"#,
      #"{"model":"test","messages":[{"role":"user","content":"x"}],"stream":1}"#,
      #"{"model":"test","messages":[{"role":"user","content":"x"}],"tools":[]}"#,
      #"{"model":"test","messages":[{"role":"user","content":null}]}"#
    ]
    for item in invalid {
      do { _ = try parse(item); fatalError("Accepted invalid request") } catch is LocalChatRequest.Invalid {}
    }
    print("PASS: local chat request validation")
  }
}
