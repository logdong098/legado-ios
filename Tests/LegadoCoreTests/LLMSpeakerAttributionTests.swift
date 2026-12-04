import Foundation
import Testing
@testable import LegadoCore

private final class MockLLMProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            request.httpBody = data
        }
        Self.requests.append(request)
        let (status, body) = Self.handler?(request) ?? (500, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func completion(_ content: String) -> String {
    let object: [String: Any] = ["choices": [["message": ["role": "assistant", "content": content]]]]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

@Suite(.serialized)
struct LLMSpeakerAttributionTests {
    private let config = MultiVoiceLLMConfig(isEnabled: true, baseURL: "https://llm.example/v1/", apiKey: "test-key", model: "m")

    private func makeAttributor(cacheDirectory: URL) -> LLMSpeakerAttributor {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockLLMProtocol.self]
        return LLMSpeakerAttributor(session: URLSession(configuration: configuration), cache: LLMSpeakerCache(directory: cacheDirectory))
    }

    @Test func endpointAcceptsBaseOrFullURL() {
        #expect(config.endpoint?.absoluteString == "https://llm.example/v1/chat/completions")
        var full = config
        full.baseURL = "https://x.example/api/chat/completions"
        #expect(full.endpoint?.absoluteString == "https://x.example/api/chat/completions")
        full.apiKey = " "
        #expect(!full.isUsable)
    }

    @Test func rendersNumberedDialogue() {
        let rendered = LLMSpeakerPrompt.render(paragraphs: [
            (0, "天黑了。"),
            (1, "“住店。”林风把碎银放在柜台上，“一间上房。”"),
            (2, "掌柜说：“好嘞！”")
        ])
        #expect(rendered.text == "天黑了。\n【#1】“住店。”林风把碎银放在柜台上，【#2】“一间上房。”\n掌柜说：【#3】“好嘞！”")
        #expect(rendered.lines.map { [$0.id, $0.paragraphIndex, $0.ordinal] } == [[1, 1, 0], [2, 1, 1], [3, 2, 0]])
    }

    @Test func parsesTolerantly() throws {
        let parsed = try LLMSpeakerPrompt.parse("""
        ```json
        {"lines":[{"id":1,"speaker":"林风","gender":"male"},{"id":"2","speaker":"未知","gender":"unknown"},{"id":3,"speaker":null}]}
        ```
        """)
        #expect(parsed[1] == .init(name: "林风", gender: .male))
        #expect(parsed[2] == .init(name: nil, gender: .unknown))
        #expect(parsed[3] == .init(name: nil, gender: .unknown))
        #expect(throws: LLMSpeakerAttributor.AttributionError.self) { try LLMSpeakerPrompt.parse("我不知道") }
    }

    @Test func chunksLongChapters() {
        let paragraphs = Array(repeating: String(repeating: "字", count: 400), count: 30)
        let chunks = LLMSpeakerPrompt.chunks(of: paragraphs, maxCharacters: 5_000)
        #expect(chunks.count == 3)
        #expect(chunks.flatMap { $0.map(\.index) } == Array(0..<30))
    }

    @Test func attributesCachesAndFeedsPlanner() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("llm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        MockLLMProtocol.requests = []
        MockLLMProtocol.handler = { _ in
            (200, completion(#"{"lines":[{"id":1,"speaker":"女子","gender":"female"},{"id":2,"speaker":"林风","gender":"male"},{"id":3,"speaker":null,"gender":"unknown"}]}"#))
        }
        let paragraphs = [
            "“你到底还要瞒我多久？”一个女子的声音带着哭腔。",
            "“师妹，你听我解释……”",
            "众人纷纷议论：“这是怎么了？”"
        ]
        let attributor = makeAttributor(cacheDirectory: directory)
        let guesses = try await attributor.attribute(paragraphs: paragraphs, bookKey: "book", knownNames: ["林风"], config: config)
        #expect(guesses[0]?.first??.name == "女子")
        #expect(guesses[1]?.first??.name == "林风")
        #expect(guesses[2]?.first! == SpeakerGuess(name: nil, gender: .unknown))

        let request = try #require(MockLLMProtocol.requests.first)
        #expect(request.url?.absoluteString == "https://llm.example/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
        let messages = body?["messages"] as? [[String: String]]
        #expect(messages?.last?["content"]?.contains("已知角色：林风") == true)
        #expect(messages?.last?["content"]?.contains("【#2】“师妹，你听我解释……”") == true)

        // 第二次命中缓存，不再请求；从章节中间开始读，后面的段落也能命中。
        _ = try await attributor.attribute(paragraphs: paragraphs, bookKey: "book", knownNames: [], config: config)
        #expect(MockLLMProtocol.requests.count == 1)
        let cache = LLMSpeakerCache(directory: directory)
        let suffix = cache.lookup(paragraphs: Array(paragraphs[1...]), bookKey: "book", config: config)
        #expect(suffix.missing == 1)
        let full = cache.lookup(paragraphs: paragraphs, bookKey: "book", config: config)
        #expect(full.missing == 0)

        // 规则认不出的两句用大模型结果；大模型说不知道的保留规则结果。
        var cast = MultiVoiceBookCast()
        let settings = MultiVoiceSettings(isEnabled: true, narratorVoice: "n", unknownDialogueVoice: "u", presets: [
            .init(voice: "m", name: "男", gender: .male), .init(voice: "f", name: "女", gender: .female)
        ])
        let items = MultiVoicePlanner.plan(paragraphs: paragraphs, settings: settings, cast: &cast, guesses: full.guesses)
        let dialogue = items.filter { $0.speaker != nil || $0.voice == "u" }
        #expect(dialogue.map(\.speaker) == ["女子", "林风", nil])
        #expect(dialogue.map(\.voice) == ["f", "m", "u"])
    }

    @Test func surfacesHTTPErrorsWithoutLeakingKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("llm-\(UUID().uuidString)")
        MockLLMProtocol.handler = { _ in (401, #"{"error":"invalid api key"}"#) }
        let attributor = makeAttributor(cacheDirectory: directory)
        do {
            _ = try await attributor.attribute(paragraphs: ["他说：“好。”"], bookKey: nil, knownNames: [], config: config)
            Issue.record("应该失败")
        } catch {
            #expect(error.localizedDescription.contains("401"))
            #expect(!error.localizedDescription.contains("test-key"))
        }
    }

    @Test func oldSettingsWithoutLLMStillDecode() throws {
        let old = #"{"isEnabled":true,"narratorVoice":"n","unknownDialogueVoice":"","presets":[]}"#
        let settings = try JSONDecoder().decode(MultiVoiceSettings.self, from: Data(old.utf8))
        #expect(settings.isEnabled)
        #expect(settings.llm == MultiVoiceLLMConfig())
    }
}
