import Foundation
@main struct ChatEventTests {
    static func main() throws {
        func expect(_ line: String, _ expected: ChatEvent) throws {
            let actual = try decodeChatEvent(line)
            precondition(actual == expected)
        }
        try expect("event: response.created", .ignored)
        try expect(#"data: {"type":"response.output_text.delta","delta":"سلام"}"#, .delta("سلام"))
        try expect(#"data: {"type":"response.completed"}"#, .completed)
        for type in ["response.failed", "response.incomplete", "error"] {
            do {
                _ = try decodeChatEvent("data: {\"type\":\"\(type)\"}")
                fatalError("Expected failure for \(type)")
            } catch is ChatError {}
        }
        print("PASS: mock streaming events")
    }
}
