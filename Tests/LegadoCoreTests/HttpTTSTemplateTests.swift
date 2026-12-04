import Foundation
import Testing
@testable import LegadoCore

struct HttpTTSTemplateTests {
    @Test func exposesSpeakVariablesAsJavaScriptGlobals() throws {
        let text = "他说：\"你好\"\n第二行"
        let template = #"https://tts.example/v1,{"method":"POST","body":{"text":{{JSON.stringify(speakText)}},"speed":{{Math.min(2,speakSpeed/10)}},"same":{{java.get('speakSpeed') == speakSpeed}}}}"#
        let prepared = try LegadoURLBuilder().prepare(
            template,
            context: .init(key: text, variables: ["speakText": text, "speakSpeed": "15"])
        )
        let body = try JSONSerialization.jsonObject(with: try #require(prepared.body)) as? [String: Any]
        #expect(body?["text"] as? String == text)
        #expect(body?["speed"] as? Double == 1.5)
        #expect(body?["same"] as? Bool == true)
    }

    @Test func javaScriptNumberOneStaysNumeric() throws {
        let template = #"https://tts.example/v1,{"method":"POST","body":{"speed":{{Math.min(2,speakSpeed/10)}},"zero":{{0}},"flag":{{1 > 0}}}}"#
        let prepared = try LegadoURLBuilder().prepare(
            template,
            context: .init(key: "x", variables: ["speakText": "x", "speakSpeed": "10"])
        )
        let text = String(decoding: try #require(prepared.body), as: UTF8.self)
        #expect(text.contains(#""speed":1"#))
        #expect(text.contains(#""zero":0"#))
        #expect(text.contains(#""flag":true"#))
    }
}
