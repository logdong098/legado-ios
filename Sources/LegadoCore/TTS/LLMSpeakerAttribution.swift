import CryptoKit
import Foundation

/// 大模型识别说话人的接口配置（OpenAI 兼容的 chat/completions）。
public struct MultiVoiceLLMConfig: Codable, Hashable, Sendable {
    public var isEnabled: Bool
    /// 例如 https://api.deepseek.com/v1，也可以直接填到 /chat/completions。
    public var baseURL: String
    public var apiKey: String
    public var model: String

    public init(isEnabled: Bool = false, baseURL: String = "https://api.deepseek.com/v1", apiKey: String = "", model: String = "deepseek-chat") {
        self.isEnabled = isEnabled
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
    }

    public var isUsable: Bool {
        isEnabled && !trimmed(apiKey).isEmpty && !trimmed(model).isEmpty && endpoint != nil
    }

    public var endpoint: URL? {
        var value = trimmed(baseURL)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty else { return nil }
        if !value.hasSuffix("/chat/completions") { value += "/chat/completions" }
        guard let url = URL(string: value), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// 大模型给出的一句对白的说话人。
public struct SpeakerGuess: Codable, Hashable, Sendable {
    public var name: String?
    public var gender: SpeechGender

    public init(name: String?, gender: SpeechGender) {
        self.name = name
        self.gender = gender
    }
}

/// 段落下标 → 该段每句对白的说话人（按段内顺序）。
public typealias SpeakerGuesses = [Int: [SpeakerGuess?]]

/// 提示词构造和结果解析，纯函数，便于测试。
public enum LLMSpeakerPrompt {
    public struct Line: Hashable, Sendable {
        public var id: Int
        public var paragraphIndex: Int
        public var ordinal: Int
    }

    public static let systemPrompt = """
    你是小说对白标注助手。正文里每句对白前标了编号，形如【#3】“……”。请判断每句对白是谁说的，以及说话人的性别。
    规则：
    1. 只输出 JSON，格式：{"lines":[{"id":3,"speaker":"林风","gender":"male"}]}，每个编号一条，不要输出别的内容。
    2. speaker 用这个角色在文中最常用的称呼，同一角色前后必须写法一致；「已知角色」里有的人必须沿用列表里的写法。
    3. 说话人是群体（众人、大家）或者确实无法判断时，speaker 填 null。不要编造文中没出现的名字。
    4. gender 只能是 male、female、unknown。请尽量根据代词（他/她）、称谓（师妹/公子/老板娘/大叔）、自称（奴家/本宫/老夫/贫僧）、外貌衣着和声线描写（俏脸/红裙/胡须/女声/男声）以及中文人名习惯判断出 male 或 female，只有在完全没有线索时才填 unknown。
    5. 结合上下文判断：对话轮流、称呼（「师妹」「掌柜的」）、动作描写、代词指向都要考虑。
    """

    /// 把段落渲染成带编号的正文，返回渲染文本和编号对应的位置。
    public static func render(paragraphs: [(index: Int, text: String)], firstID: Int = 1) -> (text: String, lines: [Line]) {
        var id = firstID
        var lines: [Line] = []
        var rendered: [String] = []
        for (index, paragraph) in paragraphs {
            var ordinal = 0
            var output = ""
            for piece in DialogueSpeakerAttributor.split(paragraph) {
                if piece.isDialogue {
                    output += "【#\(id)】“\(piece.text)”"
                    lines.append(.init(id: id, paragraphIndex: index, ordinal: ordinal))
                    id += 1
                    ordinal += 1
                } else {
                    output += piece.text
                }
            }
            rendered.append(output)
        }
        return (rendered.joined(separator: "\n"), lines)
    }

    public static func userPrompt(text: String, knownNames: [String]) -> String {
        let names = knownNames.isEmpty ? "（暂无）" : knownNames.joined(separator: "、")
        return "已知角色：\(names)\n\n正文：\n\(text)"
    }

    /// 解析模型回复，容忍 ```json 包裹、id 是字符串、speaker 写成「未知」等情况。
    public static func parse(_ content: String) throws -> [Int: SpeakerGuess] {
        guard let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(content[start...end].utf8)) as? [String: Any],
              let lines = object["lines"] as? [[String: Any]] else {
            throw LLMSpeakerAttributor.AttributionError.badResponse(String(content.prefix(200)))
        }
        var result: [Int: SpeakerGuess] = [:]
        for line in lines {
            let id = (line["id"] as? Int) ?? (line["id"] as? String).flatMap { Int($0.filter(\.isNumber)) }
            guard let id else { continue }
            var name = (line["speaker"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = name, value.isEmpty || ["null", "未知", "无", "unknown", "众人", "大家"].contains(value.lowercased()) {
                name = nil
            }
            let gender = (line["gender"] as? String).flatMap { SpeechGender(rawValue: $0.lowercased()) } ?? .unknown
            result[id] = .init(name: name, gender: gender)
        }
        return result
    }

    /// 段落按字数切块，每块一次请求。
    public static func chunks(of paragraphs: [String], maxCharacters: Int = 5_000) -> [[(index: Int, text: String)]] {
        var output: [[(index: Int, text: String)]] = []
        var current: [(index: Int, text: String)] = []
        var size = 0
        for (index, paragraph) in paragraphs.enumerated() {
            if size + paragraph.count > maxCharacters, !current.isEmpty {
                output.append(current)
                current = []
                size = 0
            }
            current.append((index, paragraph))
            size += paragraph.count
        }
        if !current.isEmpty { output.append(current) }
        return output
    }
}

/// 大模型识别结果的本地缓存：按「上一段 + 本段」的内容做键，同一章从哪里开始读都能命中。
public final class LLMSpeakerCache: @unchecked Sendable {
    public static let shared = LLMSpeakerCache()
    private let directory: URL
    private let lock = NSLock()
    private var books: [String: [String: [SpeakerGuess?]]] = [:]

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/multivoice_llm", isDirectory: true)
    }

    public static func paragraphKey(previous: String?, current: String) -> String {
        let digest = SHA256.hash(data: Data(((previous ?? "") + "\u{1F}" + current).utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// 命中的段落结果；同时返回含对白但没命中的段落数。
    public func lookup(paragraphs: [String], bookKey: String, config: MultiVoiceLLMConfig) -> (guesses: SpeakerGuesses, missing: Int) {
        lock.lock()
        defer { lock.unlock() }
        let book = loadBook(Self.bookID(bookKey, config))
        var guesses: SpeakerGuesses = [:]
        var missing = 0
        for (index, paragraph) in paragraphs.enumerated() {
            guard DialogueSpeakerAttributor.split(paragraph).contains(where: \.isDialogue) else { continue }
            let key = Self.paragraphKey(previous: index > 0 ? paragraphs[index - 1] : nil, current: paragraph)
            if let value = book[key] { guesses[index] = value } else { missing += 1 }
        }
        return (guesses, missing)
    }

    public func store(_ guesses: SpeakerGuesses, paragraphs: [String], bookKey: String, config: MultiVoiceLLMConfig) {
        lock.lock()
        defer { lock.unlock() }
        let id = Self.bookID(bookKey, config)
        var book = loadBook(id)
        for (index, value) in guesses where paragraphs.indices.contains(index) {
            let key = Self.paragraphKey(previous: index > 0 ? paragraphs[index - 1] : nil, current: paragraphs[index])
            book[key] = value
        }
        books[id] = book
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(book) {
            try? data.write(to: directory.appendingPathComponent(id + ".json"), options: .atomic)
        }
    }

    public func clear(bookKey: String, config: MultiVoiceLLMConfig) {
        lock.lock()
        defer { lock.unlock() }
        let id = Self.bookID(bookKey, config)
        books[id] = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".json"))
    }

    private func loadBook(_ id: String) -> [String: [SpeakerGuess?]] {
        if let book = books[id] { return book }
        let url = directory.appendingPathComponent(id + ".json")
        let book = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: [SpeakerGuess?]].self, from: $0) } ?? [:]
        books[id] = book
        return book
    }

    private static func bookID(_ bookKey: String, _ config: MultiVoiceLLMConfig) -> String {
        paragraphKey(previous: config.model, current: bookKey)
    }
}

/// 调大模型识别说话人；同一章同时只发一次请求，结果写进缓存。
public actor LLMSpeakerAttributor {
    public enum AttributionError: Error, LocalizedError {
        case notConfigured
        case http(Int, String)
        case badResponse(String)

        public var errorDescription: String? {
            switch self {
            case .notConfigured: "大模型接口没有配置完整"
            case let .http(code, body): "大模型接口返回 \(code)：\(body)"
            case let .badResponse(body): "大模型返回的内容无法解析：\(body)"
            }
        }
    }

    public static let shared = LLMSpeakerAttributor()

    private let session: URLSession
    private let cache: LLMSpeakerCache
    private var inFlight: [String: Task<SpeakerGuesses, Error>] = [:]

    public init(session: URLSession = .shared, cache: LLMSpeakerCache = .shared) {
        self.session = session
        self.cache = cache
    }

    /// 识别一章（或一段正文）里所有对白的说话人。bookKey 为 nil 时不读写缓存（设置页测试用）。
    public func attribute(
        paragraphs: [String],
        bookKey: String?,
        knownNames: [String],
        config: MultiVoiceLLMConfig
    ) async throws -> SpeakerGuesses {
        guard config.isUsable else { throw AttributionError.notConfigured }
        if let bookKey {
            let cached = cache.lookup(paragraphs: paragraphs, bookKey: bookKey, config: config)
            if cached.missing == 0 { return cached.guesses }
        }
        let key = LLMSpeakerCache.paragraphKey(previous: (bookKey ?? "") + config.model, current: paragraphs.joined(separator: "\n"))
        if let task = inFlight[key] { return try await task.value }
        let session = session, cache = cache
        // 不跟随调用方取消：预取下一章时即使朗读停了，结果也能留在缓存里。
        let task = Task<SpeakerGuesses, Error> {
            let guesses = try await Self.request(paragraphs: paragraphs, knownNames: knownNames, config: config, session: session)
            if let bookKey { cache.store(guesses, paragraphs: paragraphs, bookKey: bookKey, config: config) }
            return guesses
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }

    private static func request(
        paragraphs: [String],
        knownNames: [String],
        config: MultiVoiceLLMConfig,
        session: URLSession
    ) async throws -> SpeakerGuesses {
        var names = knownNames
        var output: SpeakerGuesses = [:]
        for chunk in LLMSpeakerPrompt.chunks(of: paragraphs) {
            let rendered = LLMSpeakerPrompt.render(paragraphs: chunk)
            guard !rendered.lines.isEmpty else { continue }
            let content = try await complete(
                user: LLMSpeakerPrompt.userPrompt(text: rendered.text, knownNames: names),
                config: config,
                session: session
            )
            let parsed = try LLMSpeakerPrompt.parse(content)
            for line in rendered.lines {
                var list = output[line.paragraphIndex] ?? []
                while list.count <= line.ordinal { list.append(nil) }
                list[line.ordinal] = parsed[line.id]
                output[line.paragraphIndex] = list
                if let name = parsed[line.id]?.name, !names.contains(name) { names.append(name) }
            }
        }
        return output
    }

    private static func complete(user: String, config: MultiVoiceLLMConfig, session: URLSession) async throws -> String {
        guard let endpoint = config.endpoint else { throw AttributionError.notConfigured }
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "temperature": 0,
            "stream": false,
            "messages": [
                ["role": "system", "content": LLMSpeakerPrompt.systemPrompt],
                ["role": "user", "content": user]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw AttributionError.http(status, String(decoding: data.prefix(300), as: UTF8.self))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AttributionError.badResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }
        return content
    }
}
