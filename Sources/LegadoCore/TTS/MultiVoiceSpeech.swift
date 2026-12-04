import Foundation

// MARK: - 多人朗读：对白切分 + 规则识别说话人 + 角色音色分配

public enum SpeechGender: String, Codable, Hashable, Sendable, CaseIterable {
    case male, female, unknown

    public var title: String {
        switch self {
        case .male: "男"
        case .female: "女"
        case .unknown: "未知"
        }
    }
}

/// 一个朗读片段：旁白（speaker == nil）或某个角色的一句对白。
public struct VoicedSpeechSegment: Hashable, Sendable {
    public var text: String
    public var speaker: String?
    public var gender: SpeechGender
    public var isDialogue: Bool
    /// 片段所属段落在输入数组里的下标，用于阅读页高亮。
    public var paragraphIndex: Int

    public init(text: String, speaker: String?, gender: SpeechGender, isDialogue: Bool, paragraphIndex: Int) {
        self.text = text
        self.speaker = speaker
        self.gender = gender
        self.isDialogue = isDialogue
        self.paragraphIndex = paragraphIndex
    }
}

/// 基于规则的说话人识别。按顺序喂段落，内部记住已出现的角色和最近说话的人，
/// 所以同一章应该用同一个实例处理。
public struct DialogueSpeakerAttributor: Sendable {
    public private(set) var knownGenders: [String: SpeechGender]
    private var recentSpeakers: [String] = []
    /// 上一段对白的说话人；上一段没有对白或没认出来时为 nil。
    private var previousParagraphSpeaker: String?

    public init(knownGenders: [String: SpeechGender] = [:]) {
        self.knownGenders = knownGenders
    }

    public mutating func attribute(paragraphs: [String]) -> [VoicedSpeechSegment] {
        var output: [VoicedSpeechSegment] = []
        for (index, paragraph) in paragraphs.enumerated() {
            output += attribute(paragraph: paragraph, index: index)
        }
        return output
    }

    public mutating func attribute(paragraph: String, index: Int) -> [VoicedSpeechSegment] {
        let pieces = Self.split(paragraph)
        guard pieces.contains(where: \.isDialogue) else {
            previousParagraphSpeaker = nil
            return pieces.map {
                .init(text: $0.text, speaker: nil, gender: .unknown, isDialogue: false, paragraphIndex: index)
            }
        }

        // 第一遍：按「XX说：“…”」「“…”XX说」「XX做了某动作。“…”」逐句找说话人。
        var speakers: [String?] = Array(repeating: nil, count: pieces.count)
        for (offset, piece) in pieces.enumerated() where piece.isDialogue {
            let before = offset > 0 && !pieces[offset - 1].isDialogue ? pieces[offset - 1].text : nil
            let after = offset + 1 < pieces.count && !pieces[offset + 1].isDialogue ? pieces[offset + 1].text : nil
            speakers[offset] = resolveSpeaker(before: before, after: after, paragraph: paragraph)
        }

        // 第二遍：同一段里没认出的对白，沿用本段已认出的说话人；
        // 整段都没认出、且上一段是认出了说话人的对白，按两人轮流说处理。
        var paragraphSpeaker = speakers.compactMap { $0 }.first
        if paragraphSpeaker == nil,
           let previous = previousParagraphSpeaker,
           recentSpeakers.count >= 2,
           recentSpeakers.last == previous {
            paragraphSpeaker = recentSpeakers[recentSpeakers.count - 2]
        }
        var lastSpeaker: String?
        var segments: [VoicedSpeechSegment] = []
        for (offset, piece) in pieces.enumerated() {
            if piece.isDialogue {
                let speaker = speakers[offset] ?? paragraphSpeaker
                if let speaker { noteSpeaker(speaker) }
                lastSpeaker = speaker
                segments.append(.init(
                    text: piece.text,
                    speaker: speaker,
                    gender: speaker.flatMap { knownGenders[$0] } ?? .unknown,
                    isDialogue: true,
                    paragraphIndex: index
                ))
            } else {
                segments.append(.init(text: piece.text, speaker: nil, gender: .unknown, isDialogue: false, paragraphIndex: index))
            }
        }
        previousParagraphSpeaker = lastSpeaker
        return segments
    }

    private mutating func noteSpeaker(_ speaker: String) {
        recentSpeakers.removeAll { $0 == speaker }
        recentSpeakers.append(speaker)
        if recentSpeakers.count > 8 { recentSpeakers.removeFirst() }
    }

    private mutating func resolveSpeaker(before: String?, after: String?, paragraph: String) -> String? {
        if let before, let subject = Self.subject(endingClauseOf: before, nameAtStart: nameAtStart(of:)) {
            if let resolved = resolve(subject: subject, context: before) { return resolved }
        }
        if let after, let subject = Self.subject(leadingClauseOf: after) {
            if let resolved = resolve(subject: subject, context: before ?? "") { return resolved }
        }
        // 「松鼠揉了揉眼睛。“当然可以。”」这类动作描写：先找前面旁白里最后出现的已知角色，
        // 再看离引号最近的子句是不是以名字开头（「林风把碎银放在柜台上，“一间上房。”」）。
        if let before {
            if let name = lastKnownName(in: before) { return name }
            let clauses = Self.clauses(ofLastSentenceIn: before.trimmingCharacters(in: Self.trailingPunctuation))
            for clause in clauses.reversed() {
                if let name = nameAtStart(of: clause), let resolved = resolve(subject: name, context: before) {
                    return resolved
                }
            }
        }
        if let after,
           let clause = after.trimmingCharacters(in: Self.trailingPunctuation.union(Self.clauseSeparators))
            .components(separatedBy: Self.clauseSeparators).first,
           let name = nameAtStart(of: clause) {
            return resolve(subject: name, context: before ?? "")
        }
        return nil
    }

    /// 把识别出的主语变成角色名；代词「他/她」尽量指回具体角色。
    private mutating func resolve(subject: String, context: String) -> String? {
        switch subject {
        case "他", "她":
            let gender: SpeechGender = subject == "她" ? .female : .male
            // 1) 同句前文里出现的已知角色；2) 同句句首的新名字（「小红看了看天，她说」）。
            if let name = lastKnownName(in: context), knownGenders[name] != gender.opposite {
                knownGenders[name] = gender
                return name
            }
            if let name = Self.sentenceSubject(beforeLastClauseOf: context, nameAtStart: nameAtStart(of:)),
               knownGenders[name] != gender.opposite {
                knownGenders[name] = gender
                return name
            }
            // 3) 最近说过话、同性别的角色；4) 性别未知的角色，优先不是上一个说话的人（对话通常轮流）。
            if let name = recentSpeakers.last(where: { knownGenders[$0] == gender }) { return name }
            let unknown = recentSpeakers.filter { knownGenders[$0] == .unknown }
            if let name = unknown.last(where: { $0 != recentSpeakers.last }) ?? unknown.last {
                knownGenders[name] = gender
                return name
            }
            knownGenders[subject] = gender
            return subject
        case "我":
            if knownGenders[subject] == nil { knownGenders[subject] = .unknown }
            return subject
        default:
            guard Self.isPlausibleName(subject) else { return nil }
            if knownGenders[subject] == nil { knownGenders[subject] = Self.guessGender(name: subject) }
            return subject
        }
    }

    /// 子句开头的名字：优先匹配已知角色，再用「名字 + 动作字」的规则猜。
    private func nameAtStart(of clause: String) -> String? {
        let trimmed = clause.trimmingCharacters(in: .whitespaces)
        if let name = knownGenders.keys.filter({ trimmed.hasPrefix($0) }).max(by: { $0.count < $1.count }) {
            return name
        }
        return Self.leadingName(in: trimmed)
    }

    private func lastKnownName(in text: String) -> String? {
        var best: (name: String, position: String.Index)?
        for name in knownGenders.keys where name.count >= 2 {
            guard let range = text.range(of: name, options: .backwards) else { continue }
            if best == nil || range.lowerBound > best!.position
                || (range.lowerBound == best!.position && name.count > best!.name.count) {
                best = (name, range.lowerBound)
            }
        }
        return best?.name
    }

    // MARK: 文本切分

    struct Piece: Equatable {
        var text: String
        var isDialogue: Bool
    }

    private static let quotePairs: [Character: Character] = ["“": "”", "「": "」", "『": "』", "\"": "\""]

    /// 按引号把段落切成旁白和对白，去掉引号本身；只有标点的碎片直接丢掉。
    static func split(_ paragraph: String) -> [Piece] {
        var pieces: [Piece] = []
        var buffer = ""
        var closing: Character?
        func flush(isDialogue: Bool) {
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            guard text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return }
            pieces.append(.init(text: text, isDialogue: isDialogue))
        }
        for character in paragraph {
            if let close = closing {
                if character == close {
                    flush(isDialogue: true)
                    closing = nil
                } else {
                    buffer.append(character)
                }
            } else if let close = quotePairs[character] {
                flush(isDialogue: false)
                closing = close
            } else {
                buffer.append(character)
            }
        }
        // 网文常见：引号到段尾也没闭合，剩余部分按对白处理。
        flush(isDialogue: closing != nil)
        return pieces
    }

    // MARK: 主语抽取

    private static let clauseSeparators = CharacterSet(charactersIn: "，。！？；…—,.!?;~～ \u{3000}\t")
    private static let trailingPunctuation = CharacterSet(charactersIn: "：:，,　 \t")

    /// 说话动词，按长度从长到短匹配（「冷笑道」要先于「笑道」）。
    private static let speechVerbs: [String] = [
        "回答道", "解释道", "补充道", "嘟囔道", "嘀咕道", "开口道", "开口说",
        "说道", "问道", "笑道", "喊道", "叫道", "答道", "骂道", "叹道", "怒道", "喝道", "嚷道", "吼道",
        "哭道", "冷笑道", "低声道", "轻声道", "沉声道", "大声道", "道",
        "回答", "解释", "嘟囔", "嘀咕", "说", "问", "喊", "叫", "答", "骂", "嚷", "吼", "叹"
    ].sorted { $0.count > $1.count }

    /// 主语后面常见的修饰，去掉后剩下的才是名字。
    private static let modifierSuffixes: [String] = [
        "微笑着", "笑着", "哭着", "叹着气", "叹了口气", "点点头", "摇摇头", "皱着眉",
        "轻声", "低声", "大声", "小声", "沉声", "柔声", "厉声", "冷冷", "淡淡", "缓缓", "慢慢",
        "连忙", "赶紧", "急忙", "赶忙", "突然", "忽然", "立刻", "马上", "终于", "于是", "这才",
        "又", "也", "便", "就", "才", "却", "都", "还", "再", "忙", "先", "接着"
    ]

    private static let notNames: Set<String> = [
        "有人", "大家", "众人", "所有人", "别人", "对方", "这时", "然后", "接着", "于是", "最后", "只听",
        "听", "他们", "她们", "我们", "你们", "它", "你", "谁", "这", "那", "又", "也"
    ]

    private static let sentenceTerminators = CharacterSet(charactersIn: "。！？!?…\n")
    private static let groupWords = ["有人", "众人", "大家", "所有人", "一人", "两人", "几人", "人群"]
    private static let pronouns: Set<String> = ["他", "她", "我"]
    /// 句首名字后面常接的动作字，用来切出「小浣熊抬起头」里的「小浣熊」。
    private static let actionStarters = Set("抬低看点摇走站坐转揉拍把将被在从用伸叹笑皱眨想听跑回拿放推拉挠咬喝吃望瞪盯握举扶靠躺蹲跳愣哼连忙也又便就才却都还正刚已没不立突忽轻慢缓默接递指打摸抱擦往压继冲朝对")

    private enum SpeechClause {
        case notSpeech
        case missingSubject
        case subject(String)
    }

    /// 「松鼠笑着说：」→「松鼠」；「小浣熊抬起头，轻声问道：」→「小浣熊」。
    static func subject(
        endingClauseOf narration: String,
        nameAtStart: (String) -> String? = leadingName(in:)
    ) -> String? {
        let trimmed = narration.trimmingCharacters(in: trailingPunctuation)
        guard let last = trimmed.unicodeScalars.last, !clauseSeparators.contains(last) else { return nil }
        let clauses = clauses(ofLastSentenceIn: trimmed)
        guard let clause = clauses.last else { return nil }
        switch speechClause(clause) {
        case .notSpeech: return nil
        case .subject(let subject): return subject
        // 「掌柜抬起头，笑眯眯地问道：」：动词前没主语，取离它最近、开头是名字的子句。
        case .missingSubject: return clauses.dropLast().reversed().lazy.compactMap(nameAtStart).first
        }
    }

    /// 「小浣熊说。」/「，松鼠笑道。」→ 主语。
    static func subject(leadingClauseOf narration: String) -> String? {
        let trimmed = narration.trimmingCharacters(in: trailingPunctuation.union(clauseSeparators))
        let clause = trimmed.components(separatedBy: clauseSeparators).first ?? ""
        if case .subject(let subject) = speechClause(clause) { return subject }
        return nil
    }

    /// 「小红看了看天，她说：」→「小红」：最后一句的句首名字（至少要有两个子句）。
    static func sentenceSubject(
        beforeLastClauseOf context: String,
        nameAtStart: (String) -> String? = leadingName(in:)
    ) -> String? {
        let clauses = clauses(ofLastSentenceIn: context.trimmingCharacters(in: trailingPunctuation))
        return clauses.dropLast().reversed().lazy
            .compactMap(nameAtStart)
            .first { !pronouns.contains($0) }
    }

    private static func clauses(ofLastSentenceIn text: String) -> [String] {
        let sentence = text.components(separatedBy: sentenceTerminators)
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return sentence.components(separatedBy: clauseSeparators).filter { !$0.isEmpty }
    }

    static func leadingName(in rawClause: String) -> String? {
        let chars = Array(rawClause.trimmingCharacters(in: .whitespaces))
        guard let first = chars.first else { return nil }
        if pronouns.contains(String(first)) { return String(first) }
        guard chars.count >= 3, !actionStarters.contains(first) else { return nil }
        for index in 1..<min(chars.count, 5) where actionStarters.contains(chars[index]) {
            let name = String(chars[..<index])
            return isPlausibleName(name) && !groupWords.contains(where: name.contains) ? name : nil
        }
        return nil
    }

    private static func speechClause(_ rawClause: String) -> SpeechClause {
        var clause = rawClause.trimmingCharacters(in: .whitespaces)
        guard let verb = speechVerbs.first(where: { clause.hasSuffix($0) }) else { return .notSpeech }
        clause.removeLast(verb.count)
        // 「松鼠对小浣熊说」「她看着他说」：去掉对象部分（剩下的主语至少两个字或是代词）。
        if let range = clause.range(of: #"(对|向|朝|冲|跟|和|与|看着|望着|盯着|瞪着|瞥了).{0,6}$"#, options: .regularExpression),
           range.lowerBound != clause.startIndex {
            let remaining = String(clause[..<range.lowerBound])
            if remaining.count >= 2 || pronouns.contains(remaining) { clause.removeSubrange(range) }
        } else if clause.range(of: #"^(对|向|朝|冲|跟|看着|望着|盯着|瞪着)"#, options: .regularExpression) != nil {
            // 「冲后堂喊道」：整个子句只有对象，主语在前面的子句里。
            return .missingSubject
        }
        let adverb = #"((\p{Han})\2地|不耐烦地|得意地|兴奋地|生气地|委屈地|无奈地|认真地|温柔地|小心翼翼地|慢吞吞地|气呼呼地|笑眯眯地|恶狠狠地|好奇地|疑惑地|惊讶地|开心地|高兴地|愤怒地|平静地|严肃地|不屑地|犹豫地|紧张地|害羞地|激动地)$"#
        var changed = true
        while changed, !clause.isEmpty {
            changed = false
            if modifierSuffixes.contains(clause) { return .missingSubject }
            if let range = clause.range(of: adverb, options: .regularExpression) {
                clause.removeSubrange(range)
                changed = true
            } else if let suffix = modifierSuffixes.first(where: { clause.hasSuffix($0) && clause.count > $0.count }) {
                clause.removeLast(suffix.count)
                changed = true
            }
        }
        clause = clause.trimmingCharacters(in: .whitespaces)
        if clause.isEmpty { return .missingSubject }
        // 「小二压低声音说」：名字后面还跟着动作，按动作字截断。
        if clause.count > 2, let cut = Array(clause).indices.dropFirst().first(where: { actionStarters.contains(Array(clause)[$0]) }) {
            clause = String(Array(clause)[..<cut])
        }
        guard clause.count <= 6, !notNames.contains(clause), !groupWords.contains(where: clause.contains) else {
            return .notSpeech
        }
        return .subject(clause)
    }

    static func isPlausibleName(_ value: String) -> Bool {
        guard (1...6).contains(value.count), !notNames.contains(value) else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || $0 == "·" }
    }

    private static let femaleMarkers = ["女", "娘", "姐", "妹", "妈", "母", "婆", "嫂", "姑", "妃", "后", "婶", "奶",
                                        "姨", "夫人", "小姐", "公主", "丫", "妮", "婷", "娜", "莉", "媛", "她",
                                        "婉", "柔", "萱", "怡", "琳", "丽", "芳", "燕", "玲", "霞", "蓉", "倩", "薇", "瑶",
                                        "嫣", "姝", "娇", "晴", "芸", "蕾", "颖", "妍", "师妹", "师姐"]
    private static let maleMarkers = ["男", "爷", "哥", "弟", "叔", "伯", "爸", "父", "公子", "先生", "少爷", "王",
                                      "帝", "老头", "大汉", "兄", "郎", "僧", "和尚", "道士", "他"]

    static func guessGender(name: String) -> SpeechGender {
        if femaleMarkers.contains(where: name.contains) { return .female }
        if maleMarkers.contains(where: name.contains) { return .male }
        return .unknown
    }
}

private extension SpeechGender {
    var opposite: SpeechGender {
        switch self {
        case .male: .female
        case .female: .male
        case .unknown: .unknown
        }
    }
}

// MARK: - 音色

public struct MultiVoicePreset: Codable, Hashable, Identifiable, Sendable {
    /// 引擎模板里 `speakVoice` 的取值，例如 Fish Audio 的 reference_id。
    public var voice: String
    public var name: String
    public var gender: SpeechGender
    public var id: String { voice }

    public init(voice: String, name: String, gender: SpeechGender) {
        self.voice = voice
        self.name = name
        self.gender = gender
    }
}

/// 全局多人朗读设置。
public struct MultiVoiceSettings: Codable, Hashable, Sendable {
    public var isEnabled: Bool
    /// 旁白音色；空表示用引擎默认音色。
    public var narratorVoice: String
    /// 认不出说话人的对白；空表示和旁白一样。
    public var unknownDialogueVoice: String
    /// 角色音色池。
    public var presets: [MultiVoicePreset]
    /// 可选：用大模型识别说话人，没配或失败时用规则识别。
    public var llm: MultiVoiceLLMConfig

    public init(
        isEnabled: Bool = false,
        narratorVoice: String = "",
        unknownDialogueVoice: String = "",
        presets: [MultiVoicePreset] = [],
        llm: MultiVoiceLLMConfig = .init()
    ) {
        self.isEnabled = isEnabled
        self.narratorVoice = narratorVoice
        self.unknownDialogueVoice = unknownDialogueVoice
        self.presets = presets
        self.llm = llm
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, narratorVoice, unknownDialogueVoice, presets, llm
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        narratorVoice = try container.decodeIfPresent(String.self, forKey: .narratorVoice) ?? ""
        unknownDialogueVoice = try container.decodeIfPresent(String.self, forKey: .unknownDialogueVoice) ?? ""
        presets = try container.decodeIfPresent([MultiVoicePreset].self, forKey: .presets) ?? []
        llm = try container.decodeIfPresent(MultiVoiceLLMConfig.self, forKey: .llm) ?? .init()
    }

    /// Fish Audio 公开音色（只选了非名人的通用音色）。
    public static let fishAudioDefault = MultiVoiceSettings(
        isEnabled: false,
        narratorVoice: "4d0e64e39e4b4f31a816f133795c0db5",
        unknownDialogueVoice: "b4bdf5dc66004241a21ff2df165bf442",
        presets: [
            .init(voice: "4d0e64e39e4b4f31a816f133795c0db5", name: "温暖旁白（男）", gender: .male),
            .init(voice: "b4bdf5dc66004241a21ff2df165bf442", name: "影视解说（男）", gender: .male),
            .init(voice: "6fc59d2b56cf402eb572934114c8d8aa", name: "沉稳男声", gender: .male),
            .init(voice: "50f22d929e5e4073af54dec153a9c980", name: "清澈少年", gender: .male),
            .init(voice: "ec240b482fc443d09ade0126b5ef7a58", name: "温和大叔", gender: .male),
            .init(voice: "8e3e5877d1be4ed6a5186b0a2774c560", name: "慈祥老人", gender: .male),
            .init(voice: "faccba1a8ac54016bcfc02761285e67f", name: "温柔女声", gender: .female),
            .init(voice: "5c353fdb312f4888836a9a5680099ef0", name: "明亮女生", gender: .female),
            .init(voice: "520314cafd9f4ee09ecb80094753bc6f", name: "知性女声", gender: .female),
            .init(voice: "bf2fc28e610b4700870d5eed26e3c1b2", name: "小女孩", gender: .female)
        ]
    )

    public func presetName(for voice: String) -> String {
        if voice.isEmpty { return "引擎默认" }
        return presets.first { $0.voice == voice }?.name ?? voice
    }
}

/// 一本书的角色表：识别到的角色、性别、分配的音色。
public struct MultiVoiceBookCast: Codable, Hashable, Sendable {
    public struct Role: Codable, Hashable, Sendable {
        public var gender: SpeechGender
        public var voice: String
        public var lineCount: Int
        /// 用户手动选过音色或性别，自动逻辑不再改。
        public var isUserAssigned: Bool

        public init(gender: SpeechGender, voice: String, lineCount: Int = 0, isUserAssigned: Bool = false) {
            self.gender = gender
            self.voice = voice
            self.lineCount = lineCount
            self.isUserAssigned = isUserAssigned
        }
    }

    public var roles: [String: Role]

    public init(roles: [String: Role] = [:]) {
        self.roles = roles
    }

    public var knownGenders: [String: SpeechGender] { roles.mapValues(\.gender) }

    /// 给片段挑音色；新角色从同性别音色池里挑用得最少的一个，并记进角色表。
    public mutating func voice(for segment: VoicedSpeechSegment, settings: MultiVoiceSettings) -> String {
        guard segment.isDialogue else { return settings.narratorVoice }
        guard let speaker = segment.speaker else {
            return settings.unknownDialogueVoice.isEmpty ? settings.narratorVoice : settings.unknownDialogueVoice
        }
        if var role = roles[speaker] {
            role.lineCount += 1
            if !role.isUserAssigned, role.gender == .unknown, segment.gender != .unknown {
                role.gender = segment.gender
                role.voice = pickVoice(gender: segment.gender, settings: settings, excluding: speaker)
            }
            roles[speaker] = role
            return role.voice
        }
        let voice = pickVoice(gender: segment.gender, settings: settings, excluding: speaker)
        roles[speaker] = .init(gender: segment.gender, voice: voice, lineCount: 1)
        return voice
    }

    private func pickVoice(gender: SpeechGender, settings: MultiVoiceSettings, excluding speaker: String) -> String {
        let reserved: Set<String> = [settings.narratorVoice, settings.unknownDialogueVoice]
        var pool = settings.presets.filter { gender == .unknown || $0.gender == gender }.map(\.voice)
        let unreserved = pool.filter { !reserved.contains($0) }
        if !unreserved.isEmpty { pool = unreserved }
        guard !pool.isEmpty else {
            return settings.unknownDialogueVoice.isEmpty ? settings.narratorVoice : settings.unknownDialogueVoice
        }
        var usage = Dictionary(uniqueKeysWithValues: pool.map { ($0, 0) })
        for (name, role) in roles where name != speaker {
            if usage[role.voice] != nil { usage[role.voice]! += 1 }
        }
        // 用量相同时按名字做稳定散列，避免每次都落到池子第一个。
        let seed = Self.stableHash(speaker)
        return pool.enumerated().min { lhs, rhs in
            let left = usage[lhs.element]!, right = usage[rhs.element]!
            if left != right { return left < right }
            return (lhs.offset + seed) % pool.count < (rhs.offset + seed) % pool.count
        }!.element
    }

    static func stableHash(_ value: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return Int(hash % 1_000_003)
    }
}

/// 设置和每本书的角色表存在 UserDefaults 里。
public struct MultiVoiceStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private static let settingsKey = "multiVoiceSettings"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadSettings() -> MultiVoiceSettings {
        guard let data = defaults.data(forKey: Self.settingsKey),
              let value = try? JSONDecoder().decode(MultiVoiceSettings.self, from: data) else {
            return .fishAudioDefault
        }
        return value
    }

    public func saveSettings(_ settings: MultiVoiceSettings) {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
    }

    public func loadCast(bookKey: String) -> MultiVoiceBookCast {
        guard let data = defaults.data(forKey: Self.castKey(bookKey)),
              let value = try? JSONDecoder().decode(MultiVoiceBookCast.self, from: data) else { return .init() }
        return value
    }

    public func saveCast(_ cast: MultiVoiceBookCast, bookKey: String) {
        if let data = try? JSONEncoder().encode(cast) { defaults.set(data, forKey: Self.castKey(bookKey)) }
    }

    private static func castKey(_ bookKey: String) -> String { "multiVoiceCast." + bookKey }
}

/// 把一段正文变成「片段 + 音色」播放列表，并更新书的角色表。
public enum MultiVoicePlanner {
    public struct Item: Hashable, Sendable {
        public var text: String
        public var voice: String
        public var paragraphIndex: Int
        public var speaker: String?

        public init(text: String, voice: String, paragraphIndex: Int, speaker: String?) {
            self.text = text
            self.voice = voice
            self.paragraphIndex = paragraphIndex
            self.speaker = speaker
        }
    }

    public static func plan(
        paragraphs: [String],
        settings: MultiVoiceSettings,
        cast: inout MultiVoiceBookCast,
        guesses: SpeakerGuesses = [:]
    ) -> [Item] {
        var attributor = DialogueSpeakerAttributor(knownGenders: cast.knownGenders)
        var segments = attributor.attribute(paragraphs: paragraphs)
        applyGuesses(guesses, to: &segments, knownGenders: attributor.knownGenders)
        // 识别过程中代词可能补全了性别，同步回角色表（用户手动改过的不动）。
        for (name, gender) in attributor.knownGenders where gender != .unknown {
            if var role = cast.roles[name], !role.isUserAssigned, role.gender == .unknown {
                role.gender = gender
                cast.roles[name] = role
            }
        }
        return segments.map { segment in
            var segment = segment
            if let speaker = segment.speaker, segment.gender == .unknown {
                segment.gender = attributor.knownGenders[speaker] ?? .unknown
            }
            return Item(
                text: segment.text,
                voice: cast.voice(for: segment, settings: settings),
                paragraphIndex: segment.paragraphIndex,
                speaker: segment.speaker
            )
        }
    }

    /// 大模型给了名字的对白用大模型的结果，没给的保留规则识别结果。
    static func applyGuesses(_ guesses: SpeakerGuesses, to segments: inout [VoicedSpeechSegment], knownGenders: [String: SpeechGender]) {
        guard !guesses.isEmpty else { return }
        var ordinals: [Int: Int] = [:]
        for index in segments.indices where segments[index].isDialogue {
            let paragraph = segments[index].paragraphIndex
            let ordinal = ordinals[paragraph, default: 0]
            ordinals[paragraph] = ordinal + 1
            guard let list = guesses[paragraph], list.indices.contains(ordinal),
                  let guess = list[ordinal], let name = guess.name else { continue }
            segments[index].speaker = name
            segments[index].gender = guess.gender != .unknown
                ? guess.gender
                : knownGenders[name] ?? DialogueSpeakerAttributor.guessGender(name: name)
        }
    }
}
