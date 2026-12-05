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

    @Test func keepsNonSpeechQuotesAsNarration() {
        let pieces = DialogueSpeakerAttributor.split("门上挂着一块牌匾，上面写着“悦来客栈”四个大字。")
        #expect(pieces == [.init(text: "门上挂着一块牌匾，上面写着“悦来客栈”四个大字。", isDialogue: false)])
        let term = DialogueSpeakerAttributor.split("他就是江湖人称“剑神”的林风，冷冷地说：“让开。”")
        #expect(term.map(\.isDialogue) == [false, true])
        #expect(term.first?.text == "他就是江湖人称“剑神”的林风，冷冷地说：")
        let embedded = DialogueSpeakerAttributor.split("“天剑宗”是江湖第一大派。")
        #expect(embedded == [.init(text: "“天剑宗”是江湖第一大派。", isDialogue: false)])
        // 真正的短对白不受影响。
        #expect(DialogueSpeakerAttributor.split("“天剑宗？”").map(\.isDialogue) == [true])
        #expect(DialogueSpeakerAttributor.split("林风点点头。“好。”").map(\.isDialogue) == [false, true])
        #expect(DialogueSpeakerAttributor.split("苏晴说：“走”").map(\.isDialogue) == [false, true])
    }

    @Test func pronounPrefersSameGenderCharacterInSentence() {
        var attributor = DialogueSpeakerAttributor()
        let segments = attributor.attribute(paragraphs: [
            "苏晴说：“你来了。”",
            "林风说：“嗯。”",
            "苏晴看着林风，她说：“坐吧。”",
            "林风望着苏晴，他说：“好。”"
        ]).filter(\.isDialogue)
        #expect(segments.map(\.speaker) == ["苏晴", "林风", "苏晴", "林风"])
        #expect(attributor.knownGenders["林风"] == .male)
        #expect(attributor.knownGenders["苏晴"] == .female)
    }

    @Test func wrongPronounGuessIsCorrectedByLaterEvidence() {
        var attributor = DialogueSpeakerAttributor()
        _ = attributor.attribute(paragraphs: [
            "阿青说：“走吧。”",
            "阿青转过身，她说：“快点。”"
        ])
        #expect(attributor.knownGenders["阿青"] == .female)
        _ = attributor.attribute(paragraphs: [
            "阿青站起来，他说：“我去。”",
            "阿青摇摇头，他说：“不。”",
            "阿青笑了，他说：“走。”"
        ])
        #expect(attributor.knownGenders["阿青"] == .male)
    }

    @Test func unresolvedPronounKeepsGenderWithoutFakeRole() {
        let settings = MultiVoiceSettings(isEnabled: true, narratorVoice: "n", unknownDialogueVoice: "um", presets: [
            .init(voice: "um", name: "男", gender: .male), .init(voice: "f1", name: "女", gender: .female)
        ])
        var cast = MultiVoiceBookCast()
        let items = MultiVoicePlanner.plan(paragraphs: ["夜深了。", "她说：“谁在外面？”", "他说：“是我。”"], settings: settings, cast: &cast)
        #expect(cast.roles.isEmpty)
        let dialogue = items.filter { ["谁在外面？", "是我。"].contains($0.text) }
        #expect(dialogue.map(\.voice) == ["f1", "um"])
    }

    @Test func titleSuffixDecidesGender() {
        #expect(DialogueSpeakerAttributor.guessGender(name: "王姐姐") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "姑爷") == .male)
        #expect(DialogueSpeakerAttributor.guessGender(name: "李家女婿") == .male)
        #expect(DialogueSpeakerAttributor.guessGender(name: "王后") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "掌柜") == .male)
        #expect(DialogueSpeakerAttributor.guessGender(name: "老板娘") == .female)
    }

    @Test func castGenderIsCorrectedAcrossChaptersUnlessUserAssigned() {
        let settings = MultiVoiceSettings(isEnabled: true, narratorVoice: "n", unknownDialogueVoice: "", presets: [
            .init(voice: "m1", name: "男", gender: .male), .init(voice: "f1", name: "女", gender: .female)
        ])
        var cast = MultiVoiceBookCast(roles: ["阿青": .init(gender: .female, voice: "f1", genderVotes: .init(female: 1))])
        let chapter = ["阿青站起来，他说：“我去。”", "阿青摇摇头，他说：“不。”", "阿青笑了，他说：“走。”"]
        var userCast = cast
        userCast.roles["阿青"]?.isUserAssigned = true
        let items = MultiVoicePlanner.plan(paragraphs: chapter, settings: settings, cast: &cast)
        #expect(cast.roles["阿青"]?.gender == .male)
        #expect(items.last?.voice == "m1")
        _ = MultiVoicePlanner.plan(paragraphs: chapter, settings: settings, cast: &userCast)
        #expect(userCast.roles["阿青"]?.voice == "f1")
    }

    @Test func oldCastWithoutVotesStillDecodes() throws {
        let old = #"{"roles":{"甲":{"gender":"male","voice":"v","lineCount":3,"isUserAssigned":false}}}"#
        let cast = try JSONDecoder().decode(MultiVoiceBookCast.self, from: Data(old.utf8))
        #expect(cast.roles["甲"]?.lineCount == 3)
        #expect(cast.roles["甲"]?.genderVotes == GenderVotes())
    }

    @Test func rejectsAdverbsAndBodyPartsAsNames() {
        let result = speakers([
            "林风说：“走吧。”",
            "胖子挠挠头说：“去哪？”",
            "林风有些诧异的说：“你不知道？”",
            "胖子一边淡淡的说：“不知道。”",
            "林风嘴里嘟囔道：“真是的。”",
            "他热情的招呼道：“进来坐！”",
            "有些诧异的说：“真的？”",
            "胖子含糊不清地说：“嗯。”"
        ])
        #expect(Array(result.map(\.1).prefix(5)) == ["林风", "胖子", "林风", "胖子", "林风"])
        #expect(result.last?.1 == "胖子")
        // 没写名字的句子按上下文猜，只要求不出现「有些诧异的」「他热情的招呼」这类假角色。
        #expect(result.allSatisfy { $0.1 == nil || ["林风", "胖子"].contains($0.1!) })
        for junk in ["有些诧异的", "一边淡淡的", "他热情的招呼", "热情的", "口水", "嘴里", "含糊", "憨憨的", "他"] {
            #expect(!DialogueSpeakerAttributor.isLikelyName(junk), "\(junk)")
        }
        #expect(DialogueSpeakerAttributor.isLikelyName("胖子"))
        #expect(DialogueSpeakerAttributor.isLikelyName("林风"))
    }

    @Test func plannerPrunesJunkRolesFromOlderVersions() {
        var cast = MultiVoiceBookCast(roles: [
            "他": .init(gender: .male, voice: "m"), "有些诧异的": .init(gender: .unknown, voice: "m"),
            "嘴里": .init(gender: .unknown, voice: "m"), "林风": .init(gender: .male, voice: "m"),
            "口水": .init(gender: .unknown, voice: "f", isUserAssigned: true)
        ])
        _ = MultiVoicePlanner.plan(paragraphs: ["天黑了。"], settings: .init(isEnabled: true), cast: &cast)
        #expect(Set(cast.roles.keys) == ["林风", "口水"])
    }

    @Test func fishAudioDefaultIncludesDiverseAndCelebrityVoicesWithoutDuplicates() {
        let presets = MultiVoiceSettings.fishAudioDefault.presets
        let voices = presets.map(\.voice)
        #expect(Set(voices).count == voices.count)
        let maleCount = presets.filter { $0.gender == .male }.count
        let femaleCount = presets.filter { $0.gender == .female }.count
        #expect(maleCount >= 25)
        #expect(femaleCount >= 45)
        let names = Set(presets.map(\.name))
        #expect(names.contains("周杰伦"))
        #expect(names.contains("郭德纲"))
        #expect(names.contains("杨幂"))
        #expect(names.contains("刘亦菲"))
        #expect(names.contains("清纯少女"))
        #expect(names.contains("高冷御姐"))
        #expect(names.contains("灵动少女"))
        #expect(names.contains("温柔邻家女孩"))
        #expect(presets.allSatisfy { $0.voice.count == 32 })
    }

    @Test func surnameWangDoesNotOverrideFemaleGivenNameWhileKingTitleIsMale() {
        #expect(DialogueSpeakerAttributor.guessGender(name: "王雪") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "王小敏") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "王姐姐") == .female)
        #expect(DialogueSpeakerAttributor.guessGender(name: "秦王") == .male)
        #expect(DialogueSpeakerAttributor.guessGender(name: "魔王") == .male)
    }

    @Test func extractsGenderFromNarrationIdentityPronounsAppearanceAndSelfReference() {
        var attributor = DialogueSpeakerAttributor()
        let segments = attributor.attribute(paragraphs: [
            "窗外飘着细雨，苏沐雪走进院子，她轻轻合上油纸伞。",
            "那名白衣女子名叫林清浅，一袭长裙随风轻扬。",
            "张铁摸了摸胡茬，他大步走向柜台。",
            "“你到底还要瞒我多久？”一个女子的声音带着哭腔。",
            "“站住！”一个低沉的男声从暗处传来。",
            "阿离冷哼一声：“本宫岂会怕你？”",
            "林清浅问：“你没事吧？”",
            "苏沐雪微笑道：“无妨。”",
            "张铁喊道：“快过来！”"
        ])
        #expect(attributor.knownGenders["苏沐雪"] == .female)
        #expect(attributor.knownGenders["林清浅"] == .female)
        #expect(attributor.knownGenders["张铁"] == .male)
        #expect(attributor.knownGenders["阿离"] == .female)

        let femaleUnattributed = segments.first { $0.text == "你到底还要瞒我多久？" }
        #expect(femaleUnattributed?.speaker == nil)
        #expect(femaleUnattributed?.gender == .female)

        let maleUnattributed = segments.first { $0.text == "站住！" }
        #expect(maleUnattributed?.speaker == nil)
        #expect(maleUnattributed?.gender == .male)
    }

    @Test func extractsGenderFromAddresseeVocativeAndMidChapterEvidence() {
        let settings = MultiVoiceSettings(isEnabled: true, narratorVoice: "n", unknownDialogueVoice: "m0", presets: [
            .init(voice: "m0", name: "男0", gender: .male),
            .init(voice: "m1", name: "男1", gender: .male),
            .init(voice: "f1", name: "女1", gender: .female)
        ])
        var cast = MultiVoiceBookCast()
        let items = MultiVoicePlanner.plan(
            paragraphs: [
                "阿青说：“我们先出发。”",
                "林风对阿青说：“师妹，小心前面。”",
                "阿青俏脸微红，她轻轻点头。"
            ],
            settings: settings,
            cast: &cast
        )
        #expect(cast.roles["阿青"]?.gender == .female)
        // 本章后段确认性别后，本章第一句也同步用女声音色。
        let firstAqingLine = items.first { $0.text == "我们先出发。" }
        #expect(firstAqingLine?.voice == "f1")
    }

    @Test func splitWithRangesTracksExactUTF16Positions() {
        let paragraph = "林风笑道：“客官，请进。”说完转身离开。"
        let parts = DialogueSpeakerAttributor.splitWithRanges(paragraph)
        let ns = paragraph as NSString
        #expect(parts.count == 3)
        #expect(ns.substring(with: parts[0].utf16Range) == "林风笑道：")
        #expect(ns.substring(with: parts[1].utf16Range) == "客官，请进。")
        #expect(ns.substring(with: parts[2].utf16Range) == "说完转身离开。")
    }

    @Test func progressEstimatorTurnsPageMidSentenceWhenCrossingPageBoundary() {
        // 一句长话从第 1 页末尾（UTF-16 0..<10）跨到第 2 页（10..<30）。
        let text = "林风推开客栈的大门，缓步走到柜台前放下碎银子。"
        let range = NSRange(location: 0, length: text.utf16.count)
        let pages = [NSRange(location: 0, length: 10), NSRange(location: 10, length: text.utf16.count - 10)]

        let startPos = SpeechProgressEstimator.contentPosition(text: text, utf16Range: range, fraction: 0.05)
        #expect(SpeechPageFollower.pageIndex(forUTF16Position: startPos, in: pages) == 0)

        let midPos = SpeechProgressEstimator.contentPosition(text: text, utf16Range: range, fraction: 0.55)
        #expect(midPos >= 10)
        #expect(SpeechPageFollower.pageIndex(forUTF16Position: midPos, in: pages) == 1)
    }

    @Test func textSlicerStartsFromCurrentPageWithoutRewindingIntoPreviousPage() {
        let paragraphs: [(id: Int, text: String)] = [
            (0, "第一段。"),
            (5, "　　前半段在第一页，后半段在第二页。"),
            (24, "第三段继续。")
        ]
        // 第 2 页首字位于第 2 段中间（offset = 15，指向「后半段在第二页。」）。
        let sliced = SpeechTextSlicer.slice(paragraphs: paragraphs, fromUTF16Position: 15)
        #expect(sliced == [
            .init(text: "后半段在第二页。", utf16Offset: 15, paragraphIndex: 1),
            .init(text: "第三段继续。", utf16Offset: 24, paragraphIndex: 2)
        ])

        // 落在段落末尾标点上时，跳过无字碎片，直接从下一段起播。
        let atPunctuation = SpeechTextSlicer.slice(paragraphs: paragraphs, fromUTF16Position: 22)
        #expect(atPunctuation == [
            .init(text: "第三段继续。", utf16Offset: 24, paragraphIndex: 2)
        ])

        // 从章首起播时自动去掉全角缩进并保留准确偏移。
        let fromStart = SpeechTextSlicer.slice(paragraphs: paragraphs, fromUTF16Position: 0)
        #expect(fromStart.map(\.utf16Offset) == [0, 7, 24])
    }

    @Test func voicePickerMatchesRolePersonaAndAvoidsSameChapterCollision() {
        let settings = MultiVoiceSettings(
            isEnabled: true,
            narratorVoice: "narrator",
            unknownDialogueVoice: "narrator",
            presets: [
                .init(voice: "narrator", name: "温暖旁白（男）", gender: .male),
                .init(voice: "m_young", name: "清澈少年", gender: .male),
                .init(voice: "m_mature", name: "温和大叔", gender: .male),
                .init(voice: "m_elder", name: "慈祥老人", gender: .male),
                .init(voice: "m_comic", name: "郭德纲", gender: .male),
                .init(voice: "f_young", name: "灵动少女", gender: .female),
                .init(voice: "f_child", name: "小女孩", gender: .female),
                .init(voice: "f_doc", name: "纪录片女声", gender: .female)
            ]
        )
        var cast = MultiVoiceBookCast()
        _ = MultiVoicePlanner.plan(
            paragraphs: [
                "苏晴说：“你好。”",
                "小丫头笑道：“姐姐好！”",
                "老爷爷缓缓道：“坐吧。”",
                "王大叔问：“吃饭了吗？”",
                "叶公子说：“刚吃完。”"
            ],
            settings: settings,
            cast: &cast
        )
        #expect(cast.roles["苏晴"]?.voice == "f_young")
        #expect(cast.roles["小丫头"]?.voice == "f_child")
        #expect(cast.roles["老爷爷"]?.voice == "m_elder")
        #expect(cast.roles["王大叔"]?.voice == "m_mature")
        #expect(cast.roles["叶公子"]?.voice == "m_young")
    }

    @Test func voicePickerAvoidsCollisionWithinSameChapterEvenWhenPoolIsSmall() {
        let settings = MultiVoiceSettings(
            isEnabled: true,
            narratorVoice: "n",
            unknownDialogueVoice: "",
            presets: [
                .init(voice: "f1", name: "灵动少女", gender: .female),
                .init(voice: "f2", name: "温柔邻家女孩", gender: .female)
            ]
        )
        // 旧章里已经有两个角色占用了 f1 和 f2，新章里的两个新女角仍必须互不撞音。
        var cast = MultiVoiceBookCast(roles: [
            "旧角色甲": .init(gender: .female, voice: "f1"),
            "旧角色乙": .init(gender: .female, voice: "f2")
        ])
        _ = MultiVoicePlanner.plan(
            paragraphs: [
                "林清浅说：“你来了。”",
                "苏沐雪笑道：“嗯。”"
            ],
            settings: settings,
            cast: &cast
        )
        #expect(cast.roles["林清浅"]?.voice != cast.roles["苏沐雪"]?.voice)
        #expect(Set([cast.roles["林清浅"]?.voice, cast.roles["苏沐雪"]?.voice]) == Set(["f1", "f2"]))
    }

    @Test func voicePickerHealsDeletedOrNarratorCollidingAutoAssignedVoice() {
        let settings = MultiVoiceSettings(
            isEnabled: true,
            narratorVoice: "n",
            unknownDialogueVoice: "",
            presets: [
                .init(voice: "n", name: "温暖旁白（男）", gender: .male),
                .init(voice: "f1", name: "温柔女声", gender: .female)
            ]
        )
        var cast = MultiVoiceBookCast(roles: [
            "苏晴": .init(gender: .female, voice: "deleted_voice", isUserAssigned: false),
            "林雪": .init(gender: .female, voice: "n", isUserAssigned: false),
            "手动角色": .init(gender: .female, voice: "deleted_voice", isUserAssigned: true)
        ])
        _ = MultiVoicePlanner.plan(
            paragraphs: [
                "苏晴说：“一。”",
                "林雪说：“二。”",
                "手动角色说：“三。”"
            ],
            settings: settings,
            cast: &cast
        )
        #expect(cast.roles["苏晴"]?.voice == "f1")
        #expect(cast.roles["林雪"]?.voice == "f1")
        #expect(cast.roles["手动角色"]?.voice == "deleted_voice")
    }
}
