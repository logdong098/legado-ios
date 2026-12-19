import Foundation

/// 多人朗读配置的导入导出文件：全局设置（旁白/音色库/大模型）+ 可选的当前书角色表。
public struct MultiVoiceConfigBundle: Codable, Hashable, Sendable {
    public static let formatIdentifier = "legado-ios.multiVoice"
    public static let currentVersion = 1

    public struct BookCast: Codable, Hashable, Sendable {
        public var bookName: String
        public var roles: [String: MultiVoiceBookCast.Role]

        public init(bookName: String, roles: [String: MultiVoiceBookCast.Role]) {
            self.bookName = bookName
            self.roles = roles
        }
    }

    public var format: String
    public var version: Int
    public var exportedAt: Date
    public var settings: MultiVoiceSettings?
    public var cast: BookCast?

    public init(
        settings: MultiVoiceSettings?,
        cast: BookCast?,
        exportedAt: Date = Date()
    ) {
        format = Self.formatIdentifier
        version = Self.currentVersion
        self.exportedAt = exportedAt
        self.settings = settings
        self.cast = cast
    }

    /// 生成导出内容；默认去掉大模型 API Key，避免分享文件时泄露。
    public static func make(
        settings: MultiVoiceSettings,
        cast: MultiVoiceBookCast?,
        bookName: String,
        includesAPIKey: Bool = false,
        exportedAt: Date = Date()
    ) -> MultiVoiceConfigBundle {
        var exported = settings
        if !includesAPIKey { exported.llm.apiKey = "" }
        let bookCast = cast.flatMap { $0.roles.isEmpty ? nil : BookCast(bookName: bookName, roles: $0.roles) }
        return MultiVoiceConfigBundle(settings: exported, cast: bookCast, exportedAt: exportedAt)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public enum ImportError: LocalizedError, Equatable {
        case unreadable
        case unsupportedVersion(Int)
        case empty

        public var errorDescription: String? {
            switch self {
            case .unreadable: "不是有效的多人朗读配置文件。"
            case .unsupportedVersion(let version): "配置文件版本 \(version) 过新，请先升级应用。"
            case .empty: "配置文件里没有可导入的内容。"
            }
        }
    }

    /// 解析导入文件。也接受只含 `MultiVoiceSettings` 的旧/手写 JSON。
    public static func decode(_ data: Data) throws -> MultiVoiceConfigBundle {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let bundle = try? decoder.decode(MultiVoiceConfigBundle.self, from: data), bundle.format == formatIdentifier {
            guard bundle.version <= currentVersion else { throw ImportError.unsupportedVersion(bundle.version) }
            guard bundle.settings != nil || bundle.cast?.roles.isEmpty == false else { throw ImportError.empty }
            return bundle
        }
        // 兼容直接导出的 MultiVoiceSettings（至少要带音色库或旁白字段，避免任意 JSON 被当成空设置导入）。
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["presets"] != nil || object["narratorVoice"] != nil,
           let settings = try? decoder.decode(MultiVoiceSettings.self, from: data) {
            return MultiVoiceConfigBundle(settings: settings, cast: nil)
        }
        throw ImportError.unreadable
    }

    // 兼容缺字段的手写文件。
    private enum CodingKeys: String, CodingKey { case format, version, exportedAt, settings, cast }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = (try? container.decodeIfPresent(Date.self, forKey: .exportedAt)) ?? Date(timeIntervalSince1970: 0)
        settings = try container.decodeIfPresent(MultiVoiceSettings.self, forKey: .settings)
        cast = try container.decodeIfPresent(BookCast.self, forKey: .cast)
    }
}

/// 把导入的配置合并进本机配置。
public enum MultiVoiceConfigMerger {
    /// 音色库按音色 ID 合并（同 ID 以导入的名称/性别为准，本机独有的保留）；旁白、未识别对白、开关用导入值；
    /// 大模型配置用导入值，但导入文件没带 API Key 时保留本机的 Key。
    public static func merge(settings imported: MultiVoiceSettings, into local: MultiVoiceSettings) -> MultiVoiceSettings {
        var result = local
        result.isEnabled = imported.isEnabled
        result.narratorVoice = imported.narratorVoice
        result.unknownDialogueVoice = imported.unknownDialogueVoice

        var presets = imported.presets
        var seen = Set(presets.map(\.voice))
        for preset in local.presets where !seen.contains(preset.voice) {
            presets.append(preset)
            seen.insert(preset.voice)
        }
        result.presets = presets

        var llm = imported.llm
        if llm.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { llm.apiKey = local.llm.apiKey }
        result.llm = llm
        return result
    }

    /// 角色表合并：同名角色以导入的为准（保留两边台词数的较大值），本机独有角色保留。
    public static func merge(cast imported: [String: MultiVoiceBookCast.Role], into local: MultiVoiceBookCast) -> MultiVoiceBookCast {
        var result = local
        for (name, role) in imported {
            var value = role
            if let existing = local.roles[name] { value.lineCount = max(existing.lineCount, role.lineCount) }
            result.roles[name] = value
        }
        return result
    }

    /// 导入角色引用了音色库里没有的音色时，返回这些音色 ID，便于提示。
    public static func missingVoices(cast: [String: MultiVoiceBookCast.Role], settings: MultiVoiceSettings) -> [String] {
        let known = Set(settings.presets.map(\.voice))
        return Set(cast.values.map(\.voice)).filter { !$0.isEmpty && !known.contains($0) }.sorted()
    }
}
