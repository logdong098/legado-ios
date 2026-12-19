import Foundation
import Testing
@testable import LegadoCore

struct MultiVoiceConfigTransferTests {
    private func sampleSettings() -> MultiVoiceSettings {
        MultiVoiceSettings(
            isEnabled: true,
            narratorVoice: "n1",
            unknownDialogueVoice: "u1",
            presets: [
                .init(voice: "n1", name: "旁白", gender: .male),
                .init(voice: "f1", name: "少女", gender: .female)
            ],
            llm: .init(isEnabled: true, baseURL: "https://api.deepseek.com/v1", apiKey: "sk-secret", model: "deepseek-chat")
        )
    }

    @Test func exportStripsAPIKeyByDefaultAndRoundTrips() throws {
        var cast = MultiVoiceBookCast()
        cast.roles["苏晴"] = .init(gender: .female, voice: "f1", lineCount: 12, isUserAssigned: true)
        let bundle = MultiVoiceConfigBundle.make(settings: sampleSettings(), cast: cast, bookName: "测试书")
        let data = try bundle.encoded()
        #expect(String(decoding: data, as: UTF8.self).contains("sk-secret") == false)

        let decoded = try MultiVoiceConfigBundle.decode(data)
        #expect(decoded.settings?.presets.count == 2)
        #expect(decoded.settings?.llm.apiKey == "")
        #expect(decoded.cast?.bookName == "测试书")
        #expect(decoded.cast?.roles["苏晴"]?.voice == "f1")
        #expect(decoded.cast?.roles["苏晴"]?.isUserAssigned == true)
    }

    @Test func exportCanIncludeAPIKeyAndOmitsEmptyCast() throws {
        let bundle = MultiVoiceConfigBundle.make(settings: sampleSettings(), cast: .init(), bookName: "书", includesAPIKey: true)
        let decoded = try MultiVoiceConfigBundle.decode(try bundle.encoded())
        #expect(decoded.settings?.llm.apiKey == "sk-secret")
        #expect(decoded.cast == nil)
    }

    @Test func decodeAcceptsBareSettingsAndRejectsGarbage() throws {
        let bare = try JSONEncoder().encode(sampleSettings())
        let decoded = try MultiVoiceConfigBundle.decode(bare)
        #expect(decoded.settings?.narratorVoice == "n1")
        #expect(decoded.cast == nil)

        #expect(throws: MultiVoiceConfigBundle.ImportError.unreadable) {
            try MultiVoiceConfigBundle.decode(Data(#"{"foo":1}"#.utf8))
        }
        #expect(throws: MultiVoiceConfigBundle.ImportError.unreadable) {
            try MultiVoiceConfigBundle.decode(Data("not json".utf8))
        }
        #expect(throws: MultiVoiceConfigBundle.ImportError.unsupportedVersion(99)) {
            try MultiVoiceConfigBundle.decode(Data(#"{"format":"legado-ios.multiVoice","version":99,"settings":{}}"#.utf8))
        }
        #expect(throws: MultiVoiceConfigBundle.ImportError.empty) {
            try MultiVoiceConfigBundle.decode(Data(#"{"format":"legado-ios.multiVoice","version":1}"#.utf8))
        }
    }

    @Test func mergeSettingsUnionsPresetsAndKeepsLocalKeyWhenMissing() {
        var local = MultiVoiceSettings(
            narratorVoice: "old",
            presets: [
                .init(voice: "f1", name: "旧名字", gender: .female),
                .init(voice: "mine", name: "自建", gender: .male)
            ],
            llm: .init(isEnabled: false, apiKey: "local-key", model: "local-model")
        )
        local.isEnabled = false
        var imported = sampleSettings()
        imported.llm.apiKey = ""

        let merged = MultiVoiceConfigMerger.merge(settings: imported, into: local)
        #expect(merged.isEnabled)
        #expect(merged.narratorVoice == "n1")
        #expect(merged.unknownDialogueVoice == "u1")
        #expect(merged.presets.map(\.voice) == ["n1", "f1", "mine"])
        #expect(merged.presets.first { $0.voice == "f1" }?.name == "少女")
        #expect(merged.llm.isEnabled)
        #expect(merged.llm.model == "deepseek-chat")
        #expect(merged.llm.apiKey == "local-key")

        let withKey = MultiVoiceConfigMerger.merge(settings: sampleSettings(), into: local)
        #expect(withKey.llm.apiKey == "sk-secret")
    }

    @Test func mergeCastOverridesSameNameAndKeepsOthers() {
        var local = MultiVoiceBookCast()
        local.roles["林风"] = .init(gender: .male, voice: "m-old", lineCount: 30)
        local.roles["掌柜"] = .init(gender: .male, voice: "m2", lineCount: 3)
        let imported: [String: MultiVoiceBookCast.Role] = [
            "林风": .init(gender: .male, voice: "m-new", lineCount: 5, isUserAssigned: true),
            "苏晴": .init(gender: .female, voice: "ghost", lineCount: 8, isUserAssigned: true)
        ]
        let merged = MultiVoiceConfigMerger.merge(cast: imported, into: local)
        #expect(merged.roles.count == 3)
        #expect(merged.roles["林风"]?.voice == "m-new")
        #expect(merged.roles["林风"]?.lineCount == 30)
        #expect(merged.roles["林风"]?.isUserAssigned == true)
        #expect(merged.roles["掌柜"]?.voice == "m2")

        let missing = MultiVoiceConfigMerger.missingVoices(cast: imported, settings: sampleSettings())
        #expect(missing == ["ghost", "m-new"])
    }
}
