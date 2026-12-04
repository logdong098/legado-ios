import Foundation
import Testing
@testable import LegadoCore

struct MultiVoiceSpeechTests {
    private func speakers(_ paragraphs: [String]) -> [(String, String?)] {
        var attributor = DialogueSpeakerAttributor()
        return attributor.attribute(paragraphs: paragraphs)
            .filter(\.isDialogue)
            .map { ($0.text, $0.speaker) }
    }

    @Test func splitsNarrationAndDialogueAndDropsPunctuationOnlyPieces() {
        let pieces = DialogueSpeakerAttributor.split("松鼠笑着说：“快进来。”")
        #expect(pieces == [
            .init(text: "松鼠笑着说：", isDialogue: false),
            .init(text: "快进来。", isDialogue: true)
        ])
        let trailing = DialogueSpeakerAttributor.split("“好。”。")
        #expect(trailing == [.init(text: "好。", isDialogue: true)])
        let unclosed = DialogueSpeakerAttributor.split("他说：「没完的话")
        #expect(unclosed.last == .init(text: "没完的话", isDialogue: true))
    }

    @Test func extractsSpeakerBeforeQuote() {
        let result = speakers([
            "松鼠笑着说：“快进来。”",
            "小浣熊抬起头，轻声问道：“你会读这本书吗？”",
            "老爷爷对小浣熊说：“坐下吧。”",
            "林黛玉冷冷地道：“我不去。”"
        ])
        #expect(result.map(\.1) == ["松鼠", "小浣熊", "老爷爷", "林黛玉"])
    }

    @Test func extractsSpeakerAfterQuoteAndSplitQuotes() {
        let result = speakers([
            "“那我们开始吧！”小浣熊说。",
            "“当然，”松鼠笑道，“快进来。”"
        ])
        #expect(result.map(\.1) == ["小浣熊", "松鼠", "松鼠"])
    }

    @Test func usesActionBeatOfKnownCharacter() {
        let result = speakers([
            "松鼠说：“你好。”",
            "松鼠揉了揉眼睛。“当然可以。”"
        ])
        #expect(result.map(\.1) == ["松鼠", "松鼠"])
    }

    @Test func alternatesBetweenTwoSpeakersForUnattributedLines() {
        let result = speakers([
            "小浣熊问：“你去哪？”",
            "松鼠答道：“回家。”",
            "“我也去。”",
            "“那走吧。”",
            "“好！”"
        ])
        #expect(result.map(\.1) == ["小浣熊", "松鼠", "小浣熊", "松鼠", "小浣熊"])
    }

    @Test func leavesUnattributableDialogueUnknown() {
        let result = speakers(["天黑了。", "“有人吗？”"])
        #expect(result.map(\.1) == [nil])
    }

    @Test func resolvesPronounsToRecentCharacters() {
        var attributor = DialogueSpeakerAttributor()
        let segments = attributor.attribute(paragraphs: [
            "张三说：“走吧。”",
            "小红看了看天，她说：“要下雨了。”",
            "他说：“带伞。”"
        ]).filter(\.isDialogue)
        #expect(segments.map(\.speaker) == ["张三", "小红", "张三"])
        #expect(attributor.knownGenders["小红"] == .female)
        #expect(attributor.knownGenders["张三"] == .male)
    }

    @Test func ignoresNonNameSubjects() {
        let result = speakers(["众人说：“好。”", "这时有人喊道：“快跑！”"])
        #expect(result.map(\.1) == [nil, nil])
    }

    @Test func handlesTypicalNovelScene() {
        var attributor = DialogueSpeakerAttributor()
        let segments = attributor.attribute(paragraphs: [
            "夜色渐深，青云镇的街道上已经没有什么行人。",
            "林风推开客栈的门，掌柜抬起头，笑眯眯地问道：“客官，住店还是打尖？”",
            "“住店。”林风把一块碎银放在柜台上，“一间上房。”",
            "“好嘞！”掌柜接过银子，冲后堂喊道：“小二，带客官上楼！”",
            "楼梯口传来一阵脚步声，一个瘦小的少年跑了出来。",
            "“客官这边请。”",
            "“你到底还要瞒我多久？”一个女子的声音带着哭腔。",
            "“师妹，你听我解释……”",
            "苏晴冷冷地道：“不必了。”",
            "林风皱了皱眉，低声问小二：“隔壁住的是什么人？”",
            "小二压低声音说：“是天剑宗的弟子，昨天就到了。”",
            "“天剑宗？”",
            "“是啊，听说是来找什么东西的。”"
        ]).filter(\.isDialogue)
        #expect(segments.map(\.speaker) == [
            "掌柜", "林风", "林风", "掌柜", "掌柜", nil, nil, nil, "苏晴", "林风", "小二", "林风", "小二"
        ])
        #expect(attributor.knownGenders["苏晴"] == .female)
    }

    @Test func guessesGenderFromName() {
        #expect(DialogueSpeakerAttributor.guessGender(name: "松鼠姐姐") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "王老爷") == .male)
        #expect(DialogueSpeakerAttributor.guessGender(name: "小浣熊") == .unknown)
    }

    @Test func castAssignsDistinctStableVoicesPerGender() {
        let settings = MultiVoiceSettings(
            isEnabled: true,
            narratorVoice: "narrator",
            unknownDialogueVoice: "unknown",
            presets: [
                .init(voice: "narrator", name: "旁白", gender: .male),
                .init(voice: "m1", name: "男1", gender: .male),
                .init(voice: "m2", name: "男2", gender: .male),
                .init(voice: "f1", name: "女1", gender: .female)
            ]
        )
        var cast = MultiVoiceBookCast()
        let items = MultiVoicePlanner.plan(
            paragraphs: [
                "天黑了。",
                "张大哥说：“走吧。”",
                "李公子说：“等等。”",
                "王姐姐说：“我也去。”",
                "“谁在那？”",
                "张大哥笑道：“是我。”"
            ],
            settings: settings,
            cast: &cast
        )
        #expect(items.first?.voice == "narrator")
        let voiceBySpeaker = Dictionary(items.compactMap { item in item.speaker.map { ($0, item.voice) } }) { first, _ in first }
        #expect(Set([voiceBySpeaker["张大哥"], voiceBySpeaker["李公子"]]) == Set(["m1", "m2"]))
        #expect(voiceBySpeaker["王姐姐"] == "f1")
        #expect(items.last?.voice == voiceBySpeaker["张大哥"])
        #expect(cast.roles["张大哥"]?.lineCount == 2)

        // 同一本书再读一章，已分配的音色保持不变；用户手动指定的优先。
        cast.roles["李公子"]?.voice = "f1"
        cast.roles["李公子"]?.isUserAssigned = true
        let again = MultiVoicePlanner.plan(paragraphs: ["李公子说：“又见面了。”"], settings: settings, cast: &cast)
        #expect(again.last?.voice == "f1")
    }

    @Test func unknownDialogueFallsBackToNarratorWhenUnset() {
        var cast = MultiVoiceBookCast()
        let settings = MultiVoiceSettings(isEnabled: true, narratorVoice: "n", unknownDialogueVoice: "", presets: [])
        let items = MultiVoicePlanner.plan(paragraphs: ["“有人吗？”", "小明说：“我在。”"], settings: settings, cast: &cast)
        #expect(items.map(\.text) == ["有人吗？", "小明说：", "我在。"])
        #expect(items.map(\.voice) == ["n", "n", "n"])
    }

    @Test func storeRoundTripsSettingsAndCast() throws {
        let defaults = try #require(UserDefaults(suiteName: "MultiVoiceSpeechTests-\(UUID().uuidString)"))
        let store = MultiVoiceStore(defaults: defaults)
        #expect(store.loadSettings() == .fishAudioDefault)
        var settings = MultiVoiceSettings.fishAudioDefault
        settings.isEnabled = true
        store.saveSettings(settings)
        #expect(store.loadSettings().isEnabled)
        store.saveCast(.init(roles: ["甲": .init(gender: .male, voice: "v")]), bookKey: "book")
        #expect(store.loadCast(bookKey: "book").roles["甲"]?.voice == "v")
        #expect(store.loadCast(bookKey: "other").roles.isEmpty)
    }

    @Test func voiceVariableReachesTemplateAndNullsWhenEmpty() throws {
        let template = #"https://tts.example/v1,{"method":"POST","body":{"reference_id":{{java.get('speakVoice') ? JSON.stringify(java.get('speakVoice')) : 'null'}}}}"#
        for (voice, expected) in [("abc123", "abc123" as String?), ("", nil)] {
            let prepared = try LegadoURLBuilder().prepare(
                template,
                context: .init(key: "x", variables: ["speakText": "x", "speakSpeed": "10", "speakVoice": voice])
            )
            let body = try JSONSerialization.jsonObject(with: try #require(prepared.body)) as? [String: Any]
            #expect(body?["reference_id"] as? String == expected)
            #expect(body?.keys.contains("reference_id") == true)
        }
    }
}
