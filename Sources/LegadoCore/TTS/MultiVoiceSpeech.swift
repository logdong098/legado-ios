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
    /// 片段在所属段落内的 UTF-16 字符范围，用于边听边看精确翻页。
    public var utf16RangeInParagraph: NSRange

    public init(
        text: String,
        speaker: String?,
        gender: SpeechGender,
        isDialogue: Bool,
        paragraphIndex: Int,
        utf16RangeInParagraph: NSRange = NSRange(location: 0, length: 0)
    ) {
        self.text = text
        self.speaker = speaker
        self.gender = gender
        self.isDialogue = isDialogue
        self.paragraphIndex = paragraphIndex
        self.utf16RangeInParagraph = utf16RangeInParagraph
    }
}

/// 基于规则的说话人识别。按顺序喂段落，内部记住已出现的角色和最近说话的人，
/// 所以同一章应该用同一个实例处理。
public struct DialogueSpeakerAttributor: Sendable {
    public private(set) var knownGenders: [String: SpeechGender]
    /// 每个角色的性别证据（名字里的称谓、代词指代），票数领先才定性别，说错的能被后面的证据纠正。
    public private(set) var genderVotes: [String: GenderVotes]
    private var recentSpeakers: [String] = []
    /// 上一段对白的说话人；上一段没有对白或没认出来时为 nil。
    private var previousParagraphSpeaker: String?

    public init(knownGenders: [String: SpeechGender] = [:], genderVotes: [String: GenderVotes] = [:]) {
        self.knownGenders = knownGenders
        self.genderVotes = genderVotes
    }

    /// 记一票性别证据：原来未知就直接采用，已有性别要被反方向领先 2 票才改。
    mutating func vote(_ name: String, _ gender: SpeechGender, weight: Int = 1) {
        guard gender != .unknown, !Self.pronouns.contains(name) else { return }
        var votes = genderVotes[name] ?? .init()
        votes.add(gender, weight: weight)
        genderVotes[name] = votes
        let current = knownGenders[name] ?? .unknown
        if let leader = votes.leader, current == .unknown || (leader != current && votes.margin >= 2) {
            knownGenders[name] = leader
        }
    }

    /// 证据明显指向另一个性别（领先 2 票以上），代词就不该指向这个人。
    private func conflicts(_ name: String, with gender: SpeechGender) -> Bool {
        let votes = genderVotes[name] ?? .init()
        let against = gender == .female ? votes.male : votes.female
        let support = gender == .female ? votes.female : votes.male
        if against - support >= 2 { return true }
        return votes.isEmpty && knownGenders[name] == gender.opposite
    }

    /// 第一次见到的角色：先按名字里的称谓或字面特征猜性别（称谓算 2 票，字面特征算 1 票，便于被上下文纠正）。
    private mutating func noteNewName(_ name: String) {
        guard knownGenders[name] == nil else { return }
        knownGenders[name] = .unknown
        let guess = Self.guessGenderWithWeight(name: name)
        if guess.gender != .unknown, genderVotes[name] == nil { vote(name, guess.gender, weight: guess.weight) }
    }

    public mutating func attribute(paragraphs: [String]) -> [VoicedSpeechSegment] {
        var output: [VoicedSpeechSegment] = []
        for (index, paragraph) in paragraphs.enumerated() {
            output += attribute(paragraph: paragraph, index: index)
        }
        return output
    }

    public mutating func attribute(paragraph: String, index: Int) -> [VoicedSpeechSegment] {
        let rangedPieces = Self.splitWithRanges(paragraph)
        let pieces = rangedPieces.map(\.piece)
        guard pieces.contains(where: \.isDialogue) else {
            // 纯旁白段落里也常有「苏沐雪走进院子，她笑了」「那白衣女子名叫林清浅」等性别线索。
            observeNarration(paragraph)
            previousParagraphSpeaker = nil
            return rangedPieces.map {
                .init(
                    text: $0.piece.text,
                    speaker: nil,
                    gender: .unknown,
                    isDialogue: false,
                    paragraphIndex: index,
                    utf16RangeInParagraph: $0.utf16Range
                )
            }
        }

        // 先扫描本段旁白里的性别线索（代词指代、称谓同位语、外貌/声音描写）。
        for piece in pieces where !piece.isDialogue {
            observeNarration(piece.text)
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
        for (offset, entry) in rangedPieces.enumerated() {
            let piece = entry.piece
            if piece.isDialogue {
                let before = offset > 0 && !pieces[offset - 1].isDialogue ? pieces[offset - 1].text : nil
                let after = offset + 1 < pieces.count && !pieces[offset + 1].isDialogue ? pieces[offset + 1].text : nil
                let raw = speakers[offset] ?? paragraphSpeaker
                // 没指到具体角色的「他/她」：说话人留空，但保留性别，选音色时用得上。
                let pronounGender: SpeechGender? = raw == "她" ? .female : raw == "他" ? .male : nil
                let speaker = pronounGender == nil ? raw : nil
                // 对白里的强自称（本宫/奴家/老夫/贫僧…）可补充或纠正说话人性别。
                let selfRefGender = Self.selfReferenceGender(in: piece.text)
                if let speaker {
                    noteSpeaker(speaker)
                    if selfRefGender != .unknown { vote(speaker, selfRefGender, weight: 2) }
                    if let before { observeAddresseeVocative(before: before, dialogue: piece.text) }
                }
                lastSpeaker = speaker
                let resolvedGender: SpeechGender
                if let pronounGender {
                    resolvedGender = pronounGender
                } else if let speaker {
                    resolvedGender = knownGenders[speaker] ?? .unknown
                } else if selfRefGender != .unknown {
                    resolvedGender = selfRefGender
                } else {
                    resolvedGender = Self.voiceCueGender(before: before, after: after)
                }
                segments.append(.init(
                    text: piece.text,
                    speaker: speaker,
                    gender: resolvedGender,
                    isDialogue: true,
                    paragraphIndex: index,
                    utf16RangeInParagraph: entry.utf16Range
                ))
            } else {
                segments.append(.init(
                    text: piece.text,
                    speaker: nil,
                    gender: .unknown,
                    isDialogue: false,
                    paragraphIndex: index,
                    utf16RangeInParagraph: entry.utf16Range
                ))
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
            let sentence = Self.clauses(ofLastSentenceIn: context.trimmingCharacters(in: Self.trailingPunctuation))
                .joined(separator: "，")
            let subjectName = Self.sentenceSubject(beforeLastClauseOf: context, nameAtStart: nameAtStart(of:))
            let mentioned = knownNames(in: sentence)
            // 1) 同句里已知是这个性别的角色（「苏晴看着林风，她说」→ 苏晴）；
            if let name = mentioned.last(where: { knownGenders[$0] == gender }) {
                vote(name, gender)
                return name
            }
            // 2) 同句的主语（句首名字）；3) 同句里最后出现的角色。性别明显不符的跳过。
            for name in [subjectName, mentioned.last].compactMap({ $0 }) where !conflicts(name, with: gender) {
                noteNewName(name)
                vote(name, gender)
                return name
            }
            // 4) 最近说过话、同性别的角色；5) 性别未知的角色，优先不是上一个说话的人（对话通常轮流）。
            if let name = recentSpeakers.last(where: { knownGenders[$0] == gender }) { return name }
            let unknown = recentSpeakers.filter { (knownGenders[$0] ?? .unknown) == .unknown }
            if let name = unknown.last(where: { $0 != recentSpeakers.last }) ?? unknown.last {
                vote(name, gender)
                return name
            }
            // 指不到具体的人：不建「他/她」角色，只把性别带给这句对白。
            return subject
        case "我":
            if knownGenders[subject] == nil { knownGenders[subject] = .unknown }
            return subject
        default:
            // 「林风嘴里」这类「已知角色 + 别的词」：取已知角色。
            if knownGenders[subject] == nil,
               let known = knownGenders.keys.filter({ $0.count >= 2 && subject.hasPrefix($0) && !Self.pronouns.contains($0) })
                .max(by: { $0.count < $1.count }) {
                return known
            }
            guard Self.isLikelyName(subject) else { return nil }
            noteNewName(subject)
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

    /// 文本里出现的已知角色，按出现位置排序。
    private func knownNames(in text: String) -> [String] {
        var found: [(name: String, position: String.Index)] = []
        for name in knownGenders.keys where name.count >= 2 && !Self.pronouns.contains(name) {
            guard let range = text.range(of: name, options: .backwards) else { continue }
            // 被更长的已知名字包含（「林风」与「林风儿」）时只保留长的。
            if found.contains(where: { $0.name.count > name.count && $0.name.contains(name) }) { continue }
            found.removeAll { name.count > $0.name.count && name.contains($0.name) }
            found.append((name, range.lowerBound))
        }
        return found.sorted { $0.position < $1.position }.map(\.name)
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

    // MARK: 旁白与对白性别证据挖掘

    /// 从旁白文本里挖掘角色性别：身份同位语、同句代词指代、外貌/声线描写。
    private mutating func observeNarration(_ narration: String) {
        let sentences = narration.components(separatedBy: Self.sentenceTerminators)
        for rawSentence in sentences {
            let sentence = rawSentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentence.count >= 3 else { continue }
            observeIdentityPatterns(in: sentence)
            observePronounsInNarration(sentence)
            observeAppearanceCues(in: sentence)
        }
    }

    /// 识别「那名白衣女子名叫林清浅」「林清浅是个绝美的女子」「叶辰这小子」等显式性别描写。
    private mutating func observeIdentityPatterns(in sentence: String) {
        // 模式 1：前面出现性别身份词 + 「名叫/叫作/叫做/名为/正是/便是/就是/叫」+ 名字
        let introMarkers = ["名叫", "叫作", "叫做", "名为", "正是", "便是", "就是"]
        for marker in introMarkers {
            guard let range = sentence.range(of: marker) else { continue }
            let prefix = String(sentence[..<range.lowerBound])
            let suffix = String(sentence[range.upperBound...])
            let nounGender = Self.explicitPersonNounGender(in: prefix)
            guard nounGender != .unknown else { continue }
            let candidate = Self.extractIntroducedName(from: suffix, knownNames: knownGenders.keys)
            if let candidate, !conflicts(candidate, with: nounGender) {
                noteNewName(candidate)
                vote(candidate, nounGender, weight: 2)
            }
        }
        // 模式 2：「<名字>是个/是一个/乃是/乃是一个/这位/这个/那个/这/那...<性别身份词>」
        let clauses = sentence.components(separatedBy: Self.clauseSeparators).filter { !$0.isEmpty }
        for clause in clauses {
            guard let name = nameAtStart(of: clause), !Self.pronouns.contains(name),
                  let afterName = clause.range(of: name)?.upperBound else { continue }
            let tail = String(clause[afterName...])
            let linkers = ["是个", "是一个", "乃是一个", "乃是", "就是个", "本是个", "这位", "这个", "那个", "这名", "那名", "这", "那"]
            guard linkers.contains(where: { tail.hasPrefix($0) }) else { continue }
            let nounGender = Self.explicitPersonNounGender(in: tail)
            if nounGender != .unknown, !conflicts(name, with: nounGender) {
                noteNewName(name)
                vote(name, nounGender, weight: 2)
            }
        }
    }

    /// 旁白同句代词指代：「苏沐雪走进房间，她笑了」「林风看着苏沐雪，她点点头」。
    private mutating func observePronounsInNarration(_ sentence: String) {
        let clauses = sentence.components(separatedBy: Self.clauseSeparators).filter { !$0.isEmpty }
        guard clauses.count >= 2 else { return }
        var mentionedInSentence: [String] = []
        if let subject = nameAtStart(of: clauses[0]), !Self.pronouns.contains(subject), Self.isLikelyName(subject) {
            mentionedInSentence.append(subject)
        }
        for (idx, clause) in clauses.enumerated() {
            // 跳过「他/她」后面紧跟说话动词的子句，那部分由 resolve(subject:) 精确处理，避免重复计票。
            let cleanClause = clause.trimmingCharacters(in: Self.trailingPunctuation)
            if case .notSpeech = Self.speechClause(cleanClause) {} else { continue }
            let pronoun: Character? = cleanClause.hasPrefix("她") ? "她" : cleanClause.hasPrefix("他") ? "他" : nil
            if idx > 0, let pronoun {
                let gender: SpeechGender = pronoun == "她" ? .female : .male
                let candidates = mentionedInSentence
                if candidates.count == 1, let only = candidates.first, !conflicts(only, with: gender) {
                    noteNewName(only)
                    vote(only, gender, weight: 1)
                } else if candidates.count >= 2 {
                    let nonConflicting = candidates.filter { !conflicts($0, with: gender) }
                    if nonConflicting.count == 1, let match = nonConflicting.first {
                        noteNewName(match)
                        vote(match, gender, weight: 1)
                    }
                }
            }
            for name in knownNames(in: clause) where !mentionedInSentence.contains(name) {
                mentionedInSentence.append(name)
            }
            if idx > 0, let lead = nameAtStart(of: clause), !Self.pronouns.contains(lead),
               Self.isLikelyName(lead), !mentionedInSentence.contains(lead) {
                mentionedInSentence.append(lead)
            }
        }
    }

    /// 旁白里带强性别倾向的外貌/衣着/声线描写（同句仅一个主语时才投票，防止错挂到旁人）。
    private mutating func observeAppearanceCues(in sentence: String) {
        let clauses = sentence.components(separatedBy: Self.clauseSeparators).filter { !$0.isEmpty }
        guard let firstClause = clauses.first,
              let subject = nameAtStart(of: firstClause),
              !Self.pronouns.contains(subject),
              Self.isLikelyName(subject) else { return }
        let otherKnown = knownNames(in: sentence).filter { $0 != subject }
        guard otherKnown.isEmpty else { return }
        let hasFemale = Self.femaleAppearanceCues.contains(where: sentence.contains)
        let hasMale = Self.maleAppearanceCues.contains(where: sentence.contains)
        guard hasFemale != hasMale else { return }
        let gender: SpeechGender = hasFemale ? .female : .male
        guard !conflicts(subject, with: gender) else { return }
        noteNewName(subject)
        vote(subject, gender, weight: 1)
    }

    /// 对话对象称呼线索：「林风对苏晴说：“师妹，小心！”」→ 给受话人记一票。
    private mutating func observeAddresseeVocative(before: String, dialogue: String) {
        let trimmed = before.trimmingCharacters(in: Self.trailingPunctuation)
        guard let range = trimmed.range(of: #"(对|向|朝|冲|问|看着|望着|盯着)([\p{Han}·]{2,5})"#, options: .regularExpression) else { return }
        let matched = String(trimmed[range])
        var target = matched
        for prefix in ["看着", "望着", "盯着", "对", "向", "朝", "冲", "问"] where target.hasPrefix(prefix) {
            target.removeFirst(prefix.count)
            break
        }
        // 去掉尾部可能粘连的说话动词。
        if let verb = Self.speechVerbs.first(where: { target.hasSuffix($0) && target.count > $0.count }) {
            target.removeLast(verb.count)
        }
        if let known = knownGenders.keys.filter({ $0.count >= 2 && target.hasPrefix($0) && !Self.pronouns.contains($0) })
            .max(by: { $0.count < $1.count }) {
            target = known
        }
        guard Self.isLikelyName(target) else { return }
        let vocative = Self.leadingVocativeGender(in: dialogue)
        guard vocative != .unknown, !conflicts(target, with: vocative) else { return }
        noteNewName(target)
        vote(target, vocative, weight: 1)
    }

    private static func extractIntroducedName<S: Sequence>(from suffix: String, knownNames: S) -> String? where S.Element == String {
        let trimmed = suffix.trimmingCharacters(in: CharacterSet(charactersIn: "「」『』“”\"' \u{3000}"))
        if let known = knownNames.filter({ $0.count >= 2 && trimmed.hasPrefix($0) && !pronouns.contains($0) })
            .max(by: { $0.count < $1.count }) {
            return known
        }
        let firstClause = trimmed.components(separatedBy: clauseSeparators).first ?? ""
        if let leading = leadingName(in: firstClause), isLikelyName(leading) { return leading }
        if (2...4).contains(firstClause.count), isLikelyName(firstClause) { return firstClause }
        return nil
    }

    private static func explicitPersonNounGender(in text: String) -> SpeechGender {
        let hasFemale = femalePersonNouns.contains(where: text.contains)
        let hasMale = malePersonNouns.contains(where: text.contains)
        if hasFemale && !hasMale { return .female }
        if hasMale && !hasFemale { return .male }
        return .unknown
    }

    static func selfReferenceGender(in dialogue: String) -> SpeechGender {
        let hasFemale = femaleSelfReferences.contains(where: dialogue.contains)
        let hasMale = maleSelfReferences.contains(where: dialogue.contains)
        if hasFemale && !hasMale { return .female }
        if hasMale && !hasFemale { return .male }
        return .unknown
    }

    static func voiceCueGender(before: String?, after: String?) -> SpeechGender {
        for text in [before, after].compactMap({ $0 }) {
            let hasFemale = femaleVoiceCues.contains(where: text.contains)
            let hasMale = maleVoiceCues.contains(where: text.contains)
            if hasFemale && !hasMale { return .female }
            if hasMale && !hasFemale { return .male }
        }
        return .unknown
    }

    private static func leadingVocativeGender(in dialogue: String) -> SpeechGender {
        let firstClause = dialogue.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: clauseSeparators).first ?? ""
        guard firstClause.count <= 6 else { return .unknown }
        let hasFemale = femaleVocatives.contains(where: { firstClause.hasSuffix($0) || firstClause == $0 })
        let hasMale = maleVocatives.contains(where: { firstClause.hasSuffix($0) || firstClause == $0 })
        if hasFemale && !hasMale { return .female }
        if hasMale && !hasFemale { return .male }
        return .unknown
    }

    private static let femalePersonNouns = [
        "女子", "女孩", "女生", "女人", "姑娘", "少女", "少妇", "妇人", "老妇", "老妪", "老太太",
        "美女", "美人", "佳人", "丽人", "丫鬟", "丫头", "侍女", "宫女", "仙子", "圣女", "魔女", "妖女",
        "小姐", "千金", "公主", "郡主", "夫人", "娘娘", "王妃", "贵妃", "皇后", "太后", "师妹", "师姐", "老板娘", "闺女"
    ]
    private static let malePersonNouns = [
        "男子", "男孩", "男生", "男人", "少年", "青年", "小伙", "小伙子", "小子", "大汉", "壮汉", "汉子",
        "老汉", "老头", "老者", "老翁", "老先生", "书生", "公子", "少爷", "老爷", "大叔", "帅哥", "师兄", "师弟", "和尚", "道士"
    ]
    private static let femaleAppearanceCues = [
        "俏脸", "玉手", "樱唇", "红唇", "秀眉", "美眸", "凤眸", "柳眉", "粉拳", "娇躯", "倩影", "纤手", "纤腰",
        "酥胸", "裙摆", "长裙", "红裙", "白裙", "青裙", "罗裙", "旗袍", "嫁衣", "发簪", "步摇", "珠钗",
        "娇声", "娇喝", "娇嗔", "娇笑", "妩媚", "婀娜", "娉婷", "亭亭玉立", "梨花带雨", "楚楚可怜", "掩嘴轻笑", "掩唇轻笑"
    ]
    private static let maleAppearanceCues = [
        "喉结", "胡须", "胡子", "胡茬", "络腮胡", "剑眉", "虎背熊腰", "阳刚", "英俊", "俊朗", "俊逸", "魁梧", "伟岸", "粗犷", "浓眉大眼"
    ]
    private static let femaleSelfReferences = [
        "本宫", "本小姐", "本姑娘", "奴家", "妾身", "小女子", "臣妾", "老娘", "老身", "本公主", "本圣女", "本仙子"
    ]
    private static let maleSelfReferences = [
        "老子", "老夫", "本大爷", "本少爷", "本公子", "本王", "寡人", "小生", "贫僧", "老衲", "贫道", "洒家", "老朽", "本少"
    ]
    private static let femaleVoiceCues = [
        "女子的声音", "女声", "女音", "少女的声音", "姑娘的声音", "女孩的声音", "妇人的声音", "老妇的声音",
        "娇声", "娇喝", "娇嗔", "娇笑", "银铃般的声音", "清脆的女", "温柔的女", "尖细的女", "女人的声音"
    ]
    private static let maleVoiceCues = [
        "男子的声音", "男声", "男音", "少年的声音", "大汉的声音", "老者的声音", "老头的声音", "男孩的声音",
        "男人的声音", "粗犷的声音", "低沉的男", "沙哑的男", "浑厚的男", "雄浑的男", "苍老的男"
    ]
    private static let femaleVocatives = [
        "师妹", "师姐", "姑娘", "小姐", "女士", "姐姐", "妹妹", "嫂子", "阿姨", "奶奶", "夫人", "公主", "娘娘", "美人", "丫头", "仙子", "圣女"
    ]
    private static let maleVocatives = [
        "师兄", "师弟", "公子", "少爷", "先生", "大哥", "老弟", "兄弟", "大叔", "大爷", "老爷", "将军", "大师", "道长", "小哥", "兄台"
    ]

    // MARK: 文本切分

    struct Piece: Equatable {
        var text: String
        var isDialogue: Bool
    }

    private static let quotePairs: [Character: Character] = ["“": "”", "「": "」", "『": "』", "\"": "\""]

    /// 按引号把段落切成旁白和对白，去掉引号本身；只有标点的碎片直接丢掉。
    static func split(_ paragraph: String) -> [Piece] {
        splitWithRanges(paragraph).map(\.piece)
    }

    /// 切分的同时保留每个片段在原段落里的 UTF-16 字符范围，供阅读页边听边看精确翻页。
    static func splitWithRanges(_ paragraph: String) -> [(piece: Piece, utf16Range: NSRange)] {
        var raw: [(piece: Piece, utf16Range: NSRange)] = []
        var buffer = ""
        var bufferStartUTF16: Int?
        var utf16Cursor = 0
        var closing: Character?

        func flush(isDialogue: Bool, endUTF16: Int) {
            let full = buffer
            let start = bufferStartUTF16 ?? endUTF16
            buffer = ""
            bufferStartUTF16 = nil
            let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return }
            let leadTrim = full.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
            let range = NSRange(location: start + leadTrim, length: trimmed.utf16.count)
            raw.append((.init(text: trimmed, isDialogue: isDialogue), range))
        }

        for character in paragraph {
            let charLen = character.utf16.count
            if let close = closing {
                if character == close {
                    flush(isDialogue: true, endUTF16: utf16Cursor)
                    closing = nil
                } else {
                    if bufferStartUTF16 == nil { bufferStartUTF16 = utf16Cursor }
                    buffer.append(character)
                }
            } else if let close = quotePairs[character] {
                flush(isDialogue: false, endUTF16: utf16Cursor)
                closing = close
            } else {
                if bufferStartUTF16 == nil { bufferStartUTF16 = utf16Cursor }
                buffer.append(character)
            }
            utf16Cursor += charLen
        }
        // 网文常见：引号到段尾也没闭合，剩余部分按对白处理。
        let unclosedTail = closing != nil
        flush(isDialogue: unclosedTail, endUTF16: utf16Cursor)
        return mergingNonSpeechQuotesWithRanges(raw, lastIsUnclosed: unclosedTail)
    }

    /// 引号里不是人说的话（牌匾、称号、术语、书名等），并回旁白，用旁白的音色读。
    static func mergingNonSpeechQuotes(_ pieces: [Piece], lastIsUnclosed: Bool = false) -> [Piece] {
        let wrapped = pieces.map { ($0, NSRange(location: 0, length: $0.text.utf16.count)) }
        return mergingNonSpeechQuotesWithRanges(wrapped, lastIsUnclosed: lastIsUnclosed).map(\.piece)
    }

    private static func mergingNonSpeechQuotesWithRanges(
        _ pieces: [(piece: Piece, utf16Range: NSRange)],
        lastIsUnclosed: Bool = false
    ) -> [(piece: Piece, utf16Range: NSRange)] {
        var output: [(piece: Piece, utf16Range: NSRange)] = []
        for (offset, entry) in pieces.enumerated() {
            var piece = entry.piece
            let range = entry.utf16Range
            if piece.isDialogue, !(lastIsUnclosed && offset == pieces.count - 1) {
                let before = offset > 0 && !pieces[offset - 1].piece.isDialogue ? pieces[offset - 1].piece.text : nil
                let after = offset + 1 < pieces.count && !pieces[offset + 1].piece.isDialogue ? pieces[offset + 1].piece.text : nil
                if isNonSpeechQuote(piece.text, before: before, after: after) {
                    piece = .init(text: "“\(piece.text)”", isDialogue: false)
                }
            }
            if !piece.isDialogue, let last = output.last, !last.piece.isDialogue {
                let mergedStart = min(last.utf16Range.location, range.location)
                let mergedEnd = max(NSMaxRange(last.utf16Range), NSMaxRange(range))
                output[output.count - 1] = (
                    .init(text: last.piece.text + piece.text, isDialogue: false),
                    NSRange(location: mergedStart, length: max(mergedEnd - mergedStart, 0))
                )
            } else {
                output.append((piece, range))
            }
        }
        return output
    }

    static func isNonSpeechQuote(_ text: String, before: String?, after: String?) -> Bool {
        if let before {
            let lead = before.trimmingCharacters(in: trailingPunctuation)
            if nonSpeechLeadIns.contains(where: lead.hasSuffix) { return true }
        }
        // 嵌在句子中间、本身没有任何标点的短引号：多半是名称或强调的词，不是对白。
        guard text.count <= 12, !text.unicodeScalars.contains(where: dialoguePunctuation.contains) else { return false }
        let embeddedBefore = before?.last.map(isWordCharacter) ?? false
        let embeddedAfter = after?.first.map(isWordCharacter) ?? false
        return embeddedBefore || embeddedAfter
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    private static let dialoguePunctuation = CharacterSet(charactersIn: "，。！？!?,…；;~～—、.")
    /// 后面跟的引号内容是写的字、名称、称号，而不是说的话。
    private static let nonSpeechLeadIns = [
        "写着", "写道", "印着", "刻着", "题着", "绣着", "标着", "贴着", "挂着", "写的是", "上书",
        "称为", "称作", "叫做", "叫作", "名为", "名叫", "号称", "人称", "外号", "绰号", "被誉为", "誉为", "唤作", "所谓",
        "书名", "名字是", "字样"
    ]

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

    private static let multiCharActionStarters = ["冷哼", "冷笑", "冷冷", "微笑", "微微", "顿了顿", "皱眉", "撇嘴", "挑眉", "挑了挑", "眯起", "眯了眯"]

    static func leadingName(in rawClause: String) -> String? {
        let trimmed = rawClause.trimmingCharacters(in: .whitespaces)
        let chars = Array(trimmed)
        guard let first = chars.first else { return nil }
        if pronouns.contains(String(first)) { return String(first) }
        guard chars.count >= 3, !actionStarters.contains(first) else { return nil }
        for index in 1..<min(chars.count, 5) {
            let suffix = String(chars[index...])
            let isAction = actionStarters.contains(chars[index])
                || (index >= 2 && multiCharActionStarters.contains(where: { suffix.hasPrefix($0) }))
            if isAction {
                let name = String(chars[..<index])
                return isLikelyName(name) ? name : nil
            }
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
        // 「有些诧异的说」「他热情的招呼道」「林风淡淡地道」：状语（X的/X地）前面才可能是名字。
        if let marker = clause.range(of: "[的地]", options: .regularExpression) {
            let prefix = String(clause[..<marker.lowerBound])
            if let first = prefix.first, pronouns.contains(String(first)) {
                clause = String(first)
            } else {
                // 先去掉认识的状语（「有些」「诧异」），认不出的状语按两个字算。
                var candidate = stripNonNameSuffixes(prefix)
                if candidate == prefix { candidate = prefix.count >= 4 ? stripNonNameSuffixes(String(prefix.dropLast(2))) : "" }
                guard !candidate.isEmpty else { return .missingSubject }
                clause = candidate
            }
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
        if pronouns.contains(clause) { return .subject(clause) }
        // 「林风嘴里嘟囔道」→「林风」。
        let stripped = stripNonNameSuffixes(clause)
        if !stripped.isEmpty { clause = stripped }
        guard isLikelyName(clause) else {
            // 「嘴里嘟囔道」「有些诧异」这类不是名字，交给前面子句的句首名字。
            return notNames.contains(clause) || nonNameWords.contains(clause) ? .missingSubject : .notSpeech
        }
        return .subject(clause)
    }

    /// 更严格的名字判断：排除状语、身体部位、方位词等常被误认成名字的词。
    static func isLikelyName(_ value: String) -> Bool {
        guard isPlausibleName(value), value.count <= 6, !pronouns.contains(value),
              !nonNameWords.contains(value), !groupWords.contains(where: value.contains) else { return false }
        if value.contains(where: { "的地着了得".contains($0) }) { return false }
        if let last = value.last, "里中上内边面".contains(last), value.count <= 3 { return false }
        if nonNameWords.contains(where: { $0.count >= 2 && value.hasPrefix($0) }) { return false }
        return true
    }

    private static func stripNonNameSuffixes(_ value: String) -> String {
        var value = value
        while let word = nonNameWords.filter({ value.hasSuffix($0) }).max(by: { $0.count < $1.count }) {
            value.removeLast(word.count)
        }
        return value
    }

    /// 常被误当成说话人的词。
    private static let nonNameWords: Set<String> = [
        "有些", "有点", "一边", "一面", "随口", "顺口", "嘴里", "口里", "心里", "口中", "嘴上", "嘴巴", "嘴角",
        "含糊", "口水", "眼泪", "声音", "嘿嘿", "哈哈", "呵呵", "嘟囔", "小声", "低声", "憨憨", "喃喃", "自言自语",
        "不禁", "忍不住", "连连", "笑嘻嘻", "笑呵呵", "傻傻", "支支吾吾", "结结巴巴", "含含糊糊", "迷迷糊糊", "热情",
        "诧异", "淡淡", "冷冷", "一脸", "满脸", "脸上", "眼中", "随即", "然后", "同时", "一时", "顿时", "片刻",
        "半晌", "良久", "一句", "一声", "不由", "只是", "仍然", "依旧", "继续", "再次", "最后", "首先", "终于",
        "一个", "一名", "一位", "一道", "一阵", "几个", "几名", "几位", "那个", "这个", "那名", "这名", "那位", "这位",
        "某人", "某位", "什么", "怎么", "为何", "哪里", "这里", "那里", "外面", "里面", "门外", "门口", "窗外",
        "身后", "身旁", "耳边", "远处", "暗处", "空中", "半空"
    ]

    static func isPlausibleName(_ value: String) -> Bool {
        guard (1...6).contains(value.count), !notNames.contains(value) else { return false }
        return value.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || $0 == "·" }
    }

    /// 强性别称谓/身份词（权重 2）；避免把常见姓氏（王、姬、后）误判为称谓。
    private static let femaleTitleMarkers = [
        "掌门夫人", "老板娘", "老夫人", "姑奶奶", "老太太", "女主人", "女老板", "女医生", "小丫头", "世子妃",
        "夫人", "小姐", "公主", "师妹", "师姐", "姑娘", "少女", "女子", "女孩", "女人", "妇人", "老妇", "老妪",
        "仙子", "圣女", "魔女", "妖女", "师娘", "丫鬟", "丫头", "侍女", "宫女", "皇后", "太后", "王后", "贵妃",
        "王妃", "侧妃", "娘娘", "表妹", "表姐", "学姐", "学妹", "女帝", "女王", "女神", "女侠", "修女", "尼姑",
        "媒婆", "婆子", "千金", "郡主", "县主", "姨娘", "奶娘", "乳母", "嬷嬷", "太太", "女士", "阿姨", "奶奶",
        "婆婆", "嫂子", "姐姐", "妹妹", "妈妈", "母亲", "姑姑", "姨妈", "婶婶", "妻子", "老婆", "媳妇", "新娘",
        "母后", "皇姐", "皇妹", "闺女", "女", "娘", "姐", "妹", "妈", "母", "婆", "嫂", "姑", "妃", "婶", "奶",
        "姨", "婢", "妇", "她"
    ]
    /// 仅在非首位（后缀）时表示女性称谓的单字，避免误伤姓氏。
    private static let femaleSuffixOnlyTitles = ["后", "姬"]
    private static let maleTitleMarkers = [
        "店小二", "小伙子", "老头子", "老先生", "男主人", "男老板",
        "公子", "先生", "少爷", "老爷", "大爷", "老头", "老汉", "老者", "老翁", "大汉", "壮汉", "汉子",
        "男子", "男人", "男孩", "少年", "小子", "小伙", "青年", "大叔", "大伯", "大舅", "叔父", "伯父",
        "父亲", "爸爸", "爹爹", "爷爷", "外公", "祖父", "叔叔", "伯伯", "舅舅", "姑父", "姨父", "姐夫", "妹夫",
        "丈夫", "老公", "夫君", "相公", "郎君", "新郎", "女婿", "姑爷", "师兄", "师弟", "师父", "师叔", "师伯",
        "掌柜", "小二", "伙计", "书生", "秀才", "状元", "将军", "元帅", "统领", "侍卫", "护卫", "镖师", "捕快",
        "县令", "知府", "太守", "宰相", "丞相", "尚书", "太监", "公公", "皇上", "皇帝", "陛下", "太子", "皇子",
        "世子", "王爷", "亲王", "郡王", "国君", "君王", "天王", "龙王", "魔王", "妖王", "冥王", "仙王", "神王", "霸王",
        "道长", "道士", "真人", "天师", "和尚", "高僧", "老僧", "方丈", "住持", "老衲", "兄弟", "兄台",
        "大哥", "二哥", "三哥", "哥哥", "弟弟", "老弟", "表哥", "表弟", "堂哥", "堂弟", "学长", "学弟",
        "男神", "帅哥", "老哥", "老兄", "少侠", "大侠", "侠客", "刺客", "剑客", "浪子", "才子", "财主",
        "土匪", "强盗", "山贼", "船夫", "车夫", "农夫", "樵夫", "渔夫", "屠夫", "铁匠", "木匠", "郎中",
        "长老", "老祖", "宗主", "门主", "帮主", "城主", "庄主", "族长", "村长",
        "男", "爷", "哥", "弟", "叔", "伯", "爸", "父", "爹", "舅", "兄", "郎", "僧", "婿", "侄", "翁", "帝", "他"
    ]
    /// 仅在非首位（后缀）时表示男性称谓的单字（「秦王」「魔王」是男，但姓「王」的「王雪」不是）。
    private static let maleSuffixOnlyTitles = ["王"]

    /// 常见人名字面特征（仅在名而非姓里匹配，权重 1，便于被上下文代词覆盖）。
    private static let femaleGivenNameChars = Set("丫妮婷娜莉媛婉柔萱怡琳丽芳燕玲霞蓉倩薇瑶嫣姝娇晴芸蕾颖妍雪梅兰菊莲荷桃萍茹茜璐珊岚曼淑慧敏静美妙姿娴婧婕媚黛雯霏璇琬璃汐蕊馨彤欣琪莹琴娥娟翠霓裳莺蝶婵嫦菲珍珠凤芝蕙芷")
    private static let maleGivenNameChars = Set("龙虎刚强军伟杰峰磊浩鹏斌勇彪雄豪霸威猛钢铁柱壮魁毅骏岳坤震霆锋锐铠戈武勋凯栋梁涛炎烈昊尧舜禹钧镇鑫风")

    /// 按名字里的称谓猜性别；称谓多在名字后面，以最靠后的标记为准（「王姐姐」是女、「姑爷」「女婿」是男），
    /// 位置相同时取更长的标记；强称谓优先于字面特征。
    static func guessGender(name: String) -> SpeechGender {
        guessGenderWithWeight(name: name).gender
    }

    static func guessGenderWithWeight(name: String) -> (gender: SpeechGender, weight: Int) {
        var bestTitle: (gender: SpeechGender, end: Int, length: Int)?
        func consider(_ marker: String, gender: SpeechGender, requireNonLeading: Bool = false) {
            guard let range = name.range(of: marker, options: .backwards) else { return }
            if requireNonLeading && range.lowerBound == name.startIndex { return }
            let end = name.distance(from: name.startIndex, to: range.upperBound)
            if bestTitle == nil || end > bestTitle!.end || (end == bestTitle!.end && marker.count > bestTitle!.length) {
                bestTitle = (gender, end, marker.count)
            }
        }
        for marker in femaleTitleMarkers { consider(marker, gender: .female) }
        for marker in femaleSuffixOnlyTitles { consider(marker, gender: .female, requireNonLeading: true) }
        for marker in maleTitleMarkers { consider(marker, gender: .male) }
        for marker in maleSuffixOnlyTitles { consider(marker, gender: .male, requireNonLeading: true) }
        if let bestTitle { return (bestTitle.gender, 2) }

        // 只检查名字部分（跳过双字及以上名字的首字姓氏），避免姓「王/风/龙/梅/兰」误判。
        let givenName = name.count >= 2 ? name.dropFirst() : Substring(name)
        var femaleScore = 0
        var maleScore = 0
        for ch in givenName {
            if femaleGivenNameChars.contains(ch) { femaleScore += 1 }
            if maleGivenNameChars.contains(ch) { maleScore += 1 }
        }
        if femaleScore > maleScore { return (.female, 1) }
        if maleScore > femaleScore { return (.male, 1) }
        return (.unknown, 0)
    }
}

/// 性别证据票数。
public struct GenderVotes: Codable, Hashable, Sendable {
    public var male: Int
    public var female: Int

    public init(male: Int = 0, female: Int = 0) {
        self.male = male
        self.female = female
    }

    public var isEmpty: Bool { male == 0 && female == 0 }
    public var margin: Int { abs(male - female) }
    public var leader: SpeechGender? { male == female ? nil : male > female ? .male : .female }

    mutating func add(_ gender: SpeechGender, weight: Int = 1) {
        switch gender {
        case .male: male += weight
        case .female: female += weight
        case .unknown: break
        }
    }
}

extension SpeechGender {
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

    /// Fish Audio 公开音色（通用音色 + 热门明星音色，均为已验证可用的中文公开模型）。
    public static let fishAudioDefault = MultiVoiceSettings(
        isEnabled: false,
        narratorVoice: "4d0e64e39e4b4f31a816f133795c0db5",
        unknownDialogueVoice: "b4bdf5dc66004241a21ff2df165bf442",
        presets: [
            // 通用男声
            .init(voice: "4d0e64e39e4b4f31a816f133795c0db5", name: "温暖旁白（男）", gender: .male),
            .init(voice: "b4bdf5dc66004241a21ff2df165bf442", name: "影视解说（男）", gender: .male),
            .init(voice: "6fc59d2b56cf402eb572934114c8d8aa", name: "沉稳男声", gender: .male),
            .init(voice: "50f22d929e5e4073af54dec153a9c980", name: "清澈少年", gender: .male),
            .init(voice: "ec240b482fc443d09ade0126b5ef7a58", name: "温和大叔", gender: .male),
            .init(voice: "8e3e5877d1be4ed6a5186b0a2774c560", name: "慈祥老人", gender: .male),
            .init(voice: "59cb5986671546eaa6ca8ae6f29f6d22", name: "央视配音（男）", gender: .male),
            .init(voice: "dd43b30d04d9446a94ebe41f301229b5", name: "大气浑厚男声", gender: .male),
            .init(voice: "bbfff76fd7c74f35a04a33366574f2d6", name: "江湖男声", gender: .male),
            .init(voice: "0ab6ea77e6684c76b57bada57c414698", name: "温润书生", gender: .male),
            .init(voice: "29a7eea9ed484ef6b175da9bcfb49979", name: "自然男声", gender: .male),
            .init(voice: "534a64ca71c54ce3b1e78e9b66935eb1", name: "历史故事男声", gender: .male),
            // 明星/名人男声
            .init(voice: "c7cbda1c101c4ce8906c046f01eca1a2", name: "董宇辉", gender: .male),
            .init(voice: "7c66db6e457c4d53b1fe428a8c547953", name: "郭德纲", gender: .male),
            .init(voice: "1512d05841734931bf905d0520c272b1", name: "周杰伦", gender: .male),
            .init(voice: "aebaa2305aa2452fbdc8f41eec852a79", name: "雷军", gender: .male),
            .init(voice: "e4642e5edccd4d9ab61a69e82d4f8a14", name: "蔡徐坤", gender: .male),
            .init(voice: "1a5dbf4c3ebc482abf9f2f07b4f463f5", name: "周星驰", gender: .male),
            .init(voice: "cb03a4a3ff6a4784b319cde85a07e31c", name: "刘德华", gender: .male),
            .init(voice: "3b800339d9bc4d5f8365d976ab96fc0b", name: "沈腾", gender: .male),
            .init(voice: "9a32f25d901e48e0885dbda99b08593a", name: "撒贝宁", gender: .male),
            .init(voice: "13aeaa9c6d124fcabd3a675b846a807f", name: "康辉", gender: .male),
            .init(voice: "e9d3714610614c13830943935fc7ff25", name: "林俊杰", gender: .male),
            .init(voice: "61b33c9a45324f69a22dbb5f91a526d0", name: "薛之谦", gender: .male),
            .init(voice: "01a6ada6253943678e61c651f322927c", name: "陈建斌", gender: .male),
            .init(voice: "595142b6de204352914aeec27f64f230", name: "何炅", gender: .male),
            .init(voice: "f14ee3f62ab0434491f16d1b01cfa3ba", name: "易烊千玺", gender: .male),
            .init(voice: "9cb5d5a013294553b3ed6631806dffa7", name: "王一博", gender: .male),
            // 通用女声
            .init(voice: "faccba1a8ac54016bcfc02761285e67f", name: "温柔女声", gender: .female),
            .init(voice: "5c353fdb312f4888836a9a5680099ef0", name: "明亮女生", gender: .female),
            .init(voice: "520314cafd9f4ee09ecb80094753bc6f", name: "知性女声", gender: .female),
            .init(voice: "bf2fc28e610b4700870d5eed26e3c1b2", name: "小女孩", gender: .female),
            .init(voice: "23632847285a487d8e0c6ae5bc593c71", name: "温柔叙事女声", gender: .female),
            .init(voice: "2d1dd2d6ea8f461bb443df0fdcd05919", name: "舒缓睡前女声", gender: .female),
            .init(voice: "5a88883c20a84f378db686ac6b0bba79", name: "讲故事女声", gender: .female),
            .init(voice: "b1d6267a706e4b1297061e8fba01ac6f", name: "沉静女声", gender: .female),
            .init(voice: "a1417155aa234890aab4a18686d12849", name: "温情女学生", gender: .female),
            .init(voice: "e752df7d20cd4576af9a207520349a33", name: "甜美女声", gender: .female),
            .init(voice: "bf6c479f5a384b8d857310030035824b", name: "活力女声", gender: .female),
            .init(voice: "32ea6ed2f793439da52685ac910534ac", name: "温柔女老师", gender: .female),
            .init(voice: "188fedbaa43e40508a8fefdaddac66c6", name: "播音女声", gender: .female),
            .init(voice: "3c1546d3d3084e32bbe6f7ecd7c78102", name: "纪录片女声", gender: .female),
            .init(voice: "7f92f8afb8ec43bf81429cc1c9199cb1", name: "御姐学姐", gender: .female),
            .init(voice: "fbe02f8306fc4d3d915e9871722a39d5", name: "柔美故事女声", gender: .female),
            .init(voice: "5b50d7ae59f24c0cb447599df8ae34ab", name: "乖巧甜妹", gender: .female),
            .init(voice: "3f43595927244394858adeefd39293d1", name: "知性干练女声", gender: .female),
            // 年轻特色女声（不同声线与气质）
            .init(voice: "23e171c3bbaa4642badf9c98ca31835c", name: "清纯少女", gender: .female),
            .init(voice: "30ad478e008b4142babab2675dac1834", name: "纯真甜美少女", gender: .female),
            .init(voice: "2c0b44c053ed40788650a9d9d90d1f20", name: "清新自然少女", gender: .female),
            .init(voice: "5d2a756ccac542bcbac869e2e55b70ed", name: "清脆电台女生", gender: .female),
            .init(voice: "e069bd47f75d49a1bf6b8c7857f24ecd", name: "古风温婉女声", gender: .female),
            .init(voice: "8a88ef7d77d748e59879d8994e216e01", name: "娇俏御姐", gender: .female),
            .init(voice: "6d3b9742ddb841088cb9ff2dd43fa1a2", name: "高冷御姐", gender: .female),
            .init(voice: "bc948aa451b749bc827ccc2fd816b3e9", name: "柔和酷飒女生", gender: .female),
            .init(voice: "901be428c02c44a6b42127df1385658e", name: "慵懒迷人御姐", gender: .female),
            .init(voice: "8b1b2413e55e495f82471aa2248561c3", name: "清亮女青年", gender: .female),
            .init(voice: "7708bff4633b4f55a636fa8075160eca", name: "灵动少女", gender: .female),
            .init(voice: "efe56a050d564d57952c3fbe357bb2a4", name: "轻柔气感少女", gender: .female),
            .init(voice: "9f04aa1c1c324905bd31fb93711df970", name: "元气少女", gender: .female),
            .init(voice: "4adf7a16833c4fdbbf480dd3e5c96b3d", name: "俏皮傲娇少女", gender: .female),
            .init(voice: "4ae5b547861144abb41c7c87da293a32", name: "慵懒软萌少女", gender: .female),
            .init(voice: "3a99915e9272401798af1054f78168f3", name: "温柔邻家女孩", gender: .female),
            .init(voice: "e855dc04a51f48549b484e41c4d4d4cc", name: "甜美台湾女生", gender: .female),
            .init(voice: "aca922eff5f0446fbfd395fe03e48f35", name: "明媚温柔少女", gender: .female),
            // 明星/名人女声
            .init(voice: "3b55b3d84d2f453a98d8ca9bb24182d6", name: "邓紫棋", gender: .female),
            .init(voice: "9cb8c56838094a7ab0fcd2ec355316b9", name: "刘亦菲", gender: .female),
            .init(voice: "fc46c64b5e274c97b7d207724f2020cf", name: "杨幂", gender: .female),
            .init(voice: "3f8d37b5f1fb4110a84ef5d7bcd64334", name: "鞠婧祎", gender: .female),
            .init(voice: "08f18a5692544543a6ca5fdd1eaa328c", name: "宋雨琦", gender: .female),
            .init(voice: "a77af925ec904f468fe386e64deb8942", name: "董卿", gender: .female),
            .init(voice: "6ead71db4f704533891c8fd849e2aec6", name: "林志玲", gender: .female),
            .init(voice: "e6882dded6cb4a96b36453914dc231db", name: "田曦薇", gender: .female),
            .init(voice: "5f5e1503d3204423ade6b64338ff571a", name: "迪丽热巴", gender: .female),
            .init(voice: "05bfdcb597b541248494b1d03cc8851c", name: "白鹿", gender: .female),
            .init(voice: "0867a34327b34be2b7b92be6dd8099ba", name: "赵丽颖", gender: .female),
            .init(voice: "aa1a03c5b26440f79af948374c6c1fa3", name: "虞书欣", gender: .female)
        ]
    )

    public func presetName(for voice: String) -> String {
        if voice.isEmpty { return "引擎默认" }
        return presets.first { $0.voice == voice }?.name ?? voice
    }
}

/// 角色与音色的年龄/气质画像，用来让自动选音色更贴合人物（如少女配年轻女声、老人配苍老音色）。
public enum SpeechVoicePersona: String, Codable, Hashable, Sendable {
    case young
    case mature
    case elder
    case child
    case narratorLike

    private static let childRoleMarkers = [
        "小女孩", "小男孩", "孩童", "小孩", "幼童", "娃娃", "宝宝", "童子", "小丫头", "小丫鬟", "小屁孩", "小娃娃", "妞妞", "豆豆", "团子"
    ]
    private static let elderRoleMarkers = [
        "老头", "老汉", "老者", "老翁", "爷爷", "奶奶", "外公", "外婆", "婆婆", "老太太", "老妇", "老妪",
        "老祖", "太后", "老夫人", "太爷", "老先生", "老衲", "老僧", "老道", "老掌柜", "长老", "老魔", "老怪", "老朽", "老管家", "嬷嬷"
    ]
    private static let matureRoleMarkers = [
        "大叔", "大伯", "叔父", "伯父", "父亲", "爸爸", "爹爹", "舅舅", "老爷", "掌柜", "将军", "元帅", "统领",
        "皇帝", "皇上", "陛下", "王爷", "亲王", "宗主", "门主", "帮主", "城主", "庄主", "族长", "村长",
        "大汉", "壮汉", "汉子", "夫人", "妈妈", "母亲", "婶婶", "姨妈", "嫂子", "老板娘", "皇后", "贵妃",
        "娘娘", "王妃", "师娘", "女帝", "女王", "老师", "教授", "院长", "老板", "经理", "主任", "总管", "管家",
        "师父", "大师", "方丈", "道长", "真人", "县令", "知府", "丞相", "宰相", "大夫", "郎中",
        "叔", "伯", "爸", "父", "爹", "舅", "妈", "母", "婶", "姨", "嫂"
    ]
    private static let childPresetMarkers = ["小女孩", "萝莉", "童声", "小孩", "幼童"]
    private static let elderPresetMarkers = ["老人", "苍老", "老翁", "老妪"]
    private static let narratorPresetMarkers = ["旁白", "解说", "播音", "纪录片", "央视", "历史故事", "新闻", "董卿", "康辉", "撒贝宁"]
    private static let maturePresetMarkers = ["大叔", "沉稳", "浑厚", "江湖", "知性", "干练", "女老师", "高冷御姐", "慵懒迷人御姐", "陈建斌", "刘德华", "林志玲", "何炅"]
    /// 辨识度极强的搞笑/特色名人音色：手动可选，自动分配时适当降权以免古风/正剧角色出戏。
    static let distinctiveComedyPresets = ["郭德纲", "沈腾", "雷军", "周星驰"]

    public static func inferForRole(name: String) -> SpeechVoicePersona {
        if childRoleMarkers.contains(where: name.contains) { return .child }
        if elderRoleMarkers.contains(where: name.contains) { return .elder }
        if matureRoleMarkers.contains(where: name.contains) { return .mature }
        return .young
    }

    public static func inferForPreset(name: String) -> SpeechVoicePersona {
        if childPresetMarkers.contains(where: name.contains) { return .child }
        if elderPresetMarkers.contains(where: name.contains) { return .elder }
        if narratorPresetMarkers.contains(where: name.contains) { return .narratorLike }
        if maturePresetMarkers.contains(where: name.contains) { return .mature }
        return .young
    }

    /// 角色画像与候选音色画像的匹配惩罚分（越小越契合）。
    public func mismatchPenalty(with preset: MultiVoicePreset, roleGender: SpeechGender) -> Int {
        let presetPersona = Self.inferForPreset(name: preset.name)
        var penalty: Int
        if roleGender == .unknown {
            // 性别未知的角色避免分到童声、老人或播音腔。
            switch presetPersona {
            case .young, .mature: penalty = 0
            case .narratorLike: penalty = 12
            case .child, .elder: penalty = 25
            }
        } else {
            switch (self, presetPersona) {
            case (.child, .child), (.elder, .elder), (.mature, .mature), (.young, .young):
                penalty = 0
            case (.child, .young):
                penalty = 6
            case (.child, .mature), (.child, .narratorLike), (.child, .elder):
                penalty = 24
            case (.elder, .mature):
                penalty = 5
            case (.elder, .narratorLike):
                penalty = 10
            case (.elder, .young), (.elder, .child):
                penalty = 24
            case (.mature, .young):
                penalty = 4
            case (.mature, .elder), (.mature, .narratorLike):
                penalty = 8
            case (.mature, .child):
                penalty = 24
            case (.young, .mature):
                penalty = 5
            case (.young, .narratorLike):
                penalty = 16
            case (.young, .child), (.young, .elder):
                penalty = 24
            case (.narratorLike, .narratorLike):
                penalty = 0
            case (.narratorLike, _):
                penalty = 6
            }
        }
        if Self.distinctiveComedyPresets.contains(where: preset.name.contains) {
            penalty += 8
        }
        return penalty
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
        /// 跨章节累计的性别证据。
        public var genderVotes: GenderVotes

        public init(gender: SpeechGender, voice: String, lineCount: Int = 0, isUserAssigned: Bool = false, genderVotes: GenderVotes = .init()) {
            self.gender = gender
            self.voice = voice
            self.lineCount = lineCount
            self.isUserAssigned = isUserAssigned
            self.genderVotes = genderVotes
        }

        private enum CodingKeys: String, CodingKey { case gender, voice, lineCount, isUserAssigned, genderVotes }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            gender = try container.decodeIfPresent(SpeechGender.self, forKey: .gender) ?? .unknown
            voice = try container.decodeIfPresent(String.self, forKey: .voice) ?? ""
            lineCount = try container.decodeIfPresent(Int.self, forKey: .lineCount) ?? 0
            isUserAssigned = try container.decodeIfPresent(Bool.self, forKey: .isUserAssigned) ?? false
            genderVotes = try container.decodeIfPresent(GenderVotes.self, forKey: .genderVotes) ?? .init()
        }
    }

    public var roles: [String: Role]

    public init(roles: [String: Role] = [:]) {
        self.roles = roles
    }

    public var knownGenders: [String: SpeechGender] { roles.mapValues(\.gender) }
    public var genderVotes: [String: GenderVotes] { roles.compactMapValues { $0.genderVotes.isEmpty ? nil : $0.genderVotes } }

    /// 识别出的性别和已记的不一样时更新角色（手动改过的不动），并按新性别重新挑音色。
    public mutating func updateGender(
        _ name: String,
        to gender: SpeechGender,
        votes: GenderVotes?,
        settings: MultiVoiceSettings,
        avoiding activeVoices: Set<String> = []
    ) {
        guard var role = roles[name] else { return }
        if let votes { role.genderVotes = votes }
        if !role.isUserAssigned, gender != .unknown, role.gender != gender {
            role.gender = gender
            role.voice = pickVoice(gender: gender, settings: settings, excluding: name, avoiding: activeVoices)
        }
        roles[name] = role
    }

    /// 给片段挑音色；新角色按性别、年龄/气质画像，优先避开同章已用音色与旁白音色，尽量不重复。
    public mutating func voice(
        for segment: VoicedSpeechSegment,
        settings: MultiVoiceSettings,
        avoiding activeVoices: Set<String> = []
    ) -> String {
        guard segment.isDialogue else { return settings.narratorVoice }
        guard let speaker = segment.speaker else {
            let fallback = settings.unknownDialogueVoice.isEmpty ? settings.narratorVoice : settings.unknownDialogueVoice
            // 认不出是谁、但知道性别（「她说」「一个女子的声音」）：未识别音色性别不匹配时，优先挑同性别且不撞当前说话人的自然音色。
            guard segment.gender != .unknown else { return fallback }
            let fallbackGender = settings.presets.first(where: { $0.voice == fallback })?.gender
            guard fallbackGender != segment.gender else { return fallback }
            return pickVoice(
                gender: segment.gender,
                settings: settings,
                excluding: "",
                avoiding: activeVoices,
                seedSalt: segment.text
            )
        }
        if var role = roles[speaker] {
            role.lineCount += 1
            if !role.isUserAssigned {
                if role.gender == .unknown, segment.gender != .unknown {
                    role.gender = segment.gender
                    role.voice = pickVoice(gender: segment.gender, settings: settings, excluding: speaker, avoiding: activeVoices)
                } else if needsReassignment(role: role, settings: settings) {
                    let effectiveGender = role.gender != .unknown ? role.gender : segment.gender
                    role.gender = effectiveGender
                    role.voice = pickVoice(gender: effectiveGender, settings: settings, excluding: speaker, avoiding: activeVoices)
                }
            }
            roles[speaker] = role
            return role.voice
        }
        let voice = pickVoice(gender: segment.gender, settings: settings, excluding: speaker, avoiding: activeVoices)
        roles[speaker] = .init(gender: segment.gender, voice: voice, lineCount: 1)
        return voice
    }

    /// 自动分配的音色如果已被删出音色库、与旁白撞音、或与角色性别相反，则自动修复重选。
    private func needsReassignment(role: Role, settings: MultiVoiceSettings) -> Bool {
        guard !settings.presets.isEmpty else { return false }
        let preset = settings.presets.first { $0.voice == role.voice }
        guard let preset else { return true }
        if role.gender != .unknown, preset.gender == role.gender.opposite {
            return settings.presets.contains { $0.gender == role.gender }
        }
        if !settings.narratorVoice.isEmpty, role.voice == settings.narratorVoice {
            return settings.presets.contains {
                (role.gender == .unknown || $0.gender == role.gender) && $0.voice != settings.narratorVoice
            }
        }
        return false
    }

    private func pickVoice(
        gender: SpeechGender,
        settings: MultiVoiceSettings,
        excluding speaker: String,
        avoiding activeVoices: Set<String> = [],
        seedSalt: String = ""
    ) -> String {
        let reserved: Set<String> = [settings.narratorVoice, settings.unknownDialogueVoice]
        var pool = settings.presets.filter { gender == .unknown || $0.gender == gender }
        let unreserved = pool.filter { !reserved.contains($0.voice) }
        if !unreserved.isEmpty { pool = unreserved }
        guard !pool.isEmpty else {
            return settings.unknownDialogueVoice.isEmpty ? settings.narratorVoice : settings.unknownDialogueVoice
        }
        var usage = Dictionary(uniqueKeysWithValues: pool.map { ($0.voice, 0) })
        for (name, role) in roles where name != speaker {
            if usage[role.voice] != nil { usage[role.voice]! += 1 }
        }
        let persona = speaker.isEmpty ? SpeechVoicePersona.young : SpeechVoicePersona.inferForRole(name: speaker)
        let hashBasis = speaker.isEmpty ? seedSalt : speaker
        return pool.min { lhs, rhs in
            let leftActive = activeVoices.contains(lhs.voice) ? 1 : 0
            let rightActive = activeVoices.contains(rhs.voice) ? 1 : 0
            if leftActive != rightActive { return leftActive < rightActive }

            let leftUsage = usage[lhs.voice] ?? 0
            let rightUsage = usage[rhs.voice] ?? 0
            let leftMismatch = persona.mismatchPenalty(with: lhs, roleGender: gender)
            let rightMismatch = persona.mismatchPenalty(with: rhs, roleGender: gender)

            // 综合评分：先尽量不撞同章音色（上面已强隔离），再兼顾气质契合度与全书均衡度。
            let leftScore = leftUsage * 10 + leftMismatch
            let rightScore = rightUsage * 10 + rightMismatch
            if leftScore != rightScore { return leftScore < rightScore }
            if leftUsage != rightUsage { return leftUsage < rightUsage }
            if leftMismatch != rightMismatch { return leftMismatch < rightMismatch }

            // 得分相同时按「角色名 + 音色 ID」稳定散列，既跨次一致又不受音色库顺序影响。
            return Self.stableHash("\(hashBasis)#\(lhs.voice)") < Self.stableHash("\(hashBasis)#\(rhs.voice)")
        }!.voice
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

    public func migrateCast(from oldBookKey: String, to newBookKey: String) {
        guard oldBookKey != newBookKey else { return }
        let oldKey = Self.castKey(oldBookKey)
        let newKey = Self.castKey(newBookKey)
        guard let oldData = defaults.data(forKey: oldKey) else { return }
        if let newData = defaults.data(forKey: newKey),
           let oldCast = try? JSONDecoder().decode(MultiVoiceBookCast.self, from: oldData),
           var newCast = try? JSONDecoder().decode(MultiVoiceBookCast.self, from: newData) {
            for (name, role) in oldCast.roles where newCast.roles[name] == nil || (role.isUserAssigned && newCast.roles[name]?.isUserAssigned != true) {
                newCast.roles[name] = role
            }
            if let merged = try? JSONEncoder().encode(newCast) {
                defaults.set(merged, forKey: newKey)
            }
        } else {
            defaults.set(oldData, forKey: newKey)
        }
        defaults.removeObject(forKey: oldKey)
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
        public var utf16RangeInParagraph: NSRange

        public init(
            text: String,
            voice: String,
            paragraphIndex: Int,
            speaker: String?,
            utf16RangeInParagraph: NSRange = NSRange(location: 0, length: 0)
        ) {
            self.text = text
            self.voice = voice
            self.paragraphIndex = paragraphIndex
            self.speaker = speaker
            self.utf16RangeInParagraph = utf16RangeInParagraph
        }
    }

    public static func plan(
        paragraphs: [String],
        settings: MultiVoiceSettings,
        cast: inout MultiVoiceBookCast,
        guesses: SpeakerGuesses = [:]
    ) -> [Item] {
        // 清掉旧版本误识别出的角色（「他」「有些诧异的」「嘴里」等）；手动改过的保留。
        cast.roles = cast.roles.filter { name, role in role.isUserAssigned || DialogueSpeakerAttributor.isLikelyName(name) }
        var attributor = DialogueSpeakerAttributor(knownGenders: cast.knownGenders, genderVotes: cast.genderVotes)
        var segments = attributor.attribute(paragraphs: paragraphs)
        let modelGenders = applyGuesses(guesses, to: &segments, knownGenders: attributor.knownGenders)
        // 识别过程中性别证据可能补全或纠正了性别，同步回角色表（用户手动改过的不动）；大模型给的性别优先。
        var genders = attributor.knownGenders
        genders.merge(modelGenders) { _, model in model }
        // 统计本章已定音色的其他角色，避免同章对话的角色撞音。
        let chapterSpeakers = Set(segments.compactMap(\.speaker))
        var activeVoicesBySpeaker: [String: String] = [:]
        for name in chapterSpeakers {
            if let role = cast.roles[name], !role.voice.isEmpty {
                activeVoicesBySpeaker[name] = role.voice
            }
        }
        for (name, gender) in genders where cast.roles[name] != nil {
            let otherActive = Set(activeVoicesBySpeaker.filter { $0.key != name }.values)
            cast.updateGender(name, to: gender, votes: attributor.genderVotes[name], settings: settings, avoiding: otherActive)
            if let updated = cast.roles[name]?.voice, chapterSpeakers.contains(name) {
                activeVoicesBySpeaker[name] = updated
            }
        }
        var lastDialogueVoice: String?
        let items = segments.map { segment in
            var segment = segment
            if let speaker = segment.speaker, let resolved = genders[speaker], resolved != .unknown {
                segment.gender = resolved
            }
            let avoiding: Set<String>
            if let speaker = segment.speaker {
                avoiding = Set(activeVoicesBySpeaker.filter { $0.key != speaker }.values)
            } else {
                avoiding = lastDialogueVoice.map { [$0] } ?? []
            }
            let chosen = cast.voice(for: segment, settings: settings, avoiding: avoiding)
            if let speaker = segment.speaker {
                activeVoicesBySpeaker[speaker] = chosen
            }
            if segment.isDialogue {
                lastDialogueVoice = chosen
            }
            return Item(
                text: segment.text,
                voice: chosen,
                paragraphIndex: segment.paragraphIndex,
                speaker: segment.speaker,
                utf16RangeInParagraph: segment.utf16RangeInParagraph
            )
        }
        // 本章新出现的角色也记下性别证据，下一章接着累计。
        for (name, votes) in attributor.genderVotes where cast.roles[name] != nil {
            cast.roles[name]?.genderVotes = votes
        }
        return items
    }

    /// 大模型给了名字的对白用大模型的结果，没给的保留规则识别结果。返回大模型给出的角色性别。
    @discardableResult
    static func applyGuesses(
        _ guesses: SpeakerGuesses,
        to segments: inout [VoicedSpeechSegment],
        knownGenders: [String: SpeechGender]
    ) -> [String: SpeechGender] {
        guard !guesses.isEmpty else { return [:] }
        var modelGenders: [String: SpeechGender] = [:]
        var ordinals: [Int: Int] = [:]
        for index in segments.indices where segments[index].isDialogue {
            let paragraph = segments[index].paragraphIndex
            let ordinal = ordinals[paragraph, default: 0]
            ordinals[paragraph] = ordinal + 1
            guard let list = guesses[paragraph], list.indices.contains(ordinal), let guess = list[ordinal] else { continue }
            guard let name = guess.name else {
                // 大模型也说不清是谁，但给了性别：规则也没认出人时，至少用对性别。
                if segments[index].speaker == nil, guess.gender != .unknown { segments[index].gender = guess.gender }
                continue
            }
            segments[index].speaker = name
            if guess.gender != .unknown { modelGenders[name] = guess.gender }
            segments[index].gender = guess.gender != .unknown
                ? guess.gender
                : knownGenders[name] ?? DialogueSpeakerAttributor.guessGender(name: name)
        }
        return modelGenders
    }
}

// MARK: - 边听边看：朗读进度估算与翻页定位

/// 根据中文朗读文本与播放进度（0...1），按字和标点停顿权重估算当前读到的 UTF-16 偏移。
public enum SpeechProgressEstimator {
    private static let majorPauses = Set("。！？!?；;…")
    private static let minorPauses = Set("，、,:：—～~")
    private static let silentChars = Set("“”「」『』\"'（）()《》<>[]【】 \t\r\n　")

    /// 返回给定播放比例 `fraction`（0...1）在 `text` 中对应的 UTF-16 字符偏移。
    public static func utf16Offset(in text: String, fraction: Double) -> Int {
        let totalUTF16 = text.utf16.count
        guard totalUTF16 > 0 else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        if clamped <= 0 { return 0 }
        if clamped >= 1 { return max(totalUTF16 - 1, 0) }

        var weights: [(utf16Start: Int, weight: Double)] = []
        weights.reserveCapacity(text.count)
        var cursor = 0
        var totalWeight = 0.0
        for ch in text {
            let weight: Double
            if silentChars.contains(ch) {
                weight = 0
            } else if majorPauses.contains(ch) {
                weight = 2.5
            } else if minorPauses.contains(ch) {
                weight = 1.5
            } else {
                weight = 1.0
            }
            weights.append((cursor, weight))
            totalWeight += weight
            cursor += ch.utf16.count
        }
        guard totalWeight > 0 else {
            return min(Int(Double(totalUTF16) * clamped), max(totalUTF16 - 1, 0))
        }
        let target = totalWeight * clamped
        var accumulated = 0.0
        for entry in weights {
            accumulated += entry.weight
            if accumulated >= target {
                return entry.utf16Start
            }
        }
        return max(totalUTF16 - 1, 0)
    }

    /// 给定某个片段的 `utf16Range`（在正文里的偏移范围），按进度估算当前正文 UTF-16 位置。
    public static func contentPosition(text: String, utf16Range: NSRange, fraction: Double) -> Int {
        guard utf16Range.length > 0 else { return utf16Range.location }
        let offset = utf16Offset(in: text, fraction: fraction)
        let maxOffset = max(utf16Range.length - 1, 0)
        return utf16Range.location + min(offset, maxOffset)
    }
}

/// 根据当前朗读到的正文 UTF-16 字符位置，找到对应的页码下标（0-based）。
public enum SpeechPageFollower {
    public static func pageIndex(forUTF16Position position: Int, in pageRanges: [NSRange]) -> Int? {
        guard !pageRanges.isEmpty else { return nil }
        let pos = max(position, 0)
        if let exact = pageRanges.firstIndex(where: { pos >= $0.location && pos < NSMaxRange($0) }) {
            return exact
        }
        if let next = pageRanges.firstIndex(where: { pos < NSMaxRange($0) }) {
            return next
        }
        return pageRanges.count - 1
    }
}

/// 从指定正文 UTF-16 偏移（例如翻到的第 2 页首字）切出待朗读段落：
/// 若偏移落在某段中间，则从该偏移开始切片，避免起播时把画面倒翻回上一页。
public enum SpeechTextSlicer {
    public struct Entry: Equatable, Sendable {
        public var text: String
        public var utf16Offset: Int
        public var paragraphIndex: Int

        public init(text: String, utf16Offset: Int, paragraphIndex: Int) {
            self.text = text
            self.utf16Offset = utf16Offset
            self.paragraphIndex = paragraphIndex
        }
    }

    public static func slice(
        paragraphs: [(id: Int, text: String)],
        fromUTF16Position position: Int
    ) -> [Entry] {
        guard !paragraphs.isEmpty else { return [] }
        let target = max(position, 0)
        let start = paragraphs.lastIndex(where: { $0.id <= target }) ?? 0
        var result: [Entry] = []
        result.reserveCapacity(paragraphs.count - start)
        for index in start..<paragraphs.count {
            let paragraph = paragraphs[index]
            let rawText: String
            let baseOffset: Int
            if index == start, target > paragraph.id {
                let relative = target - paragraph.id
                let utf16 = paragraph.text.utf16
                if relative < utf16.count {
                    let utf16Index = utf16.index(utf16.startIndex, offsetBy: relative)
                    // 对齐到合法的 Character 边界，避免切在 emoji/代理对中间。
                    let safeIndex = utf16Index.samePosition(in: paragraph.text)
                        ?? paragraph.text.index(after: paragraph.text.index(before: utf16Index))
                    let actualRelative = utf16.distance(from: utf16.startIndex, to: safeIndex.samePosition(in: utf16) ?? utf16Index)
                    rawText = String(paragraph.text[safeIndex...])
                    baseOffset = paragraph.id + actualRelative
                } else {
                    continue
                }
            } else {
                rawText = paragraph.text
                baseOffset = paragraph.id
            }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
                continue
            }
            let leadTrim = rawText.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
            result.append(.init(text: trimmed, utf16Offset: baseOffset + leadTrim, paragraphIndex: index))
        }
        return result
    }
}
