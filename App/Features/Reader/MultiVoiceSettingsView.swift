import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// 试听某个音色。
@MainActor
final class MultiVoicePreviewPlayer: ObservableObject {
    @Published private(set) var playingVoice: String?
    @Published var errorMessage: String?
    private let service = HttpTTSService()
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?

    func toggle(engine: HttpTTS, voice: String, text: String) {
        if playingVoice == voice {
            stop()
            return
        }
        stop()
        playingVoice = voice
        errorMessage = nil
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await service.audio(engine: engine, text: text, speechRate: 10, voice: voice)
                try Task.checkCancellation()
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try? AVAudioSession.sharedInstance().setActive(true)
                let player = try AVAudioPlayer(data: audio.data)
                self.player = player
                player.play()
                let duration = player.duration
                try await Task.sleep(nanoseconds: UInt64(max(duration, 0.5) * 1_000_000_000))
                if self.playingVoice == voice { self.playingVoice = nil }
            } catch is CancellationError {
            } catch {
                self.errorMessage = error.localizedDescription
                self.playingVoice = nil
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        playingVoice = nil
    }
}

/// 持有试听播放器但不发布变更，避免点击试听时触发整个 Form 重绘。
@MainActor
private final class MultiVoicePreviewBox: ObservableObject {
    let player = MultiVoicePreviewPlayer()
}

private struct MultiVoicePreviewButton: View {
    @ObservedObject var preview: MultiVoicePreviewPlayer
    let engine: HttpTTS?
    let engineSupportsVoice: Bool
    let voice: String
    let text: String

    var body: some View {
        if let engine, engineSupportsVoice {
            Button {
                preview.toggle(engine: engine, voice: voice, text: text)
            } label: {
                Image(systemName: preview.playingVoice == voice ? "stop.circle" : "play.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(preview.playingVoice == voice ? "停止试听" : "试听音色")
        }
    }
}

private struct MultiVoicePreviewErrorSection: View {
    @ObservedObject var preview: MultiVoicePreviewPlayer

    var body: some View {
        if let error = preview.errorMessage {
            Section {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct VoicePickerTarget: Identifiable {
    enum Kind {
        case narrator
        case unknownDialogue
        case role(String)
    }

    let id: String
    let kind: Kind
    let title: String
    let currentVoice: String
    let emptyTitle: String
    let preferredGender: SpeechGender
}

private struct MultiVoiceSelectorRow: View {
    let title: String
    let valueTitle: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(valueTitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}

private struct MultiVoiceRoleRow: View {
    let name: String
    let role: MultiVoiceBookCast.Role
    let voiceTitle: String
    let engine: HttpTTS?
    let engineSupportsVoice: Bool
    let preview: MultiVoicePreviewPlayer
    let genderBinding: Binding<SpeechGender>
    let onPickVoice: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).font(.headline)
                Text("\(role.lineCount) 句").font(.caption).foregroundStyle(.secondary)
                Spacer()
                MultiVoicePreviewButton(
                    preview: preview,
                    engine: engine,
                    engineSupportsVoice: engineSupportsVoice,
                    voice: role.voice,
                    text: "我是\(name)。"
                )
            }
            Picker("性别", selection: genderBinding) {
                ForEach(SpeechGender.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            MultiVoiceSelectorRow(title: "音色", valueTitle: voiceTitle, onTap: onPickVoice)
                .padding(.top, 2)
        }
        .padding(.vertical, 2)
    }
}

private struct MultiVoicePresetRow: View {
    let preset: MultiVoicePreset
    let engine: HttpTTS?
    let engineSupportsVoice: Bool
    let preview: MultiVoicePreviewPlayer

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(preset.name)
                Text("\(preset.gender.title) · \(preset.voice)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            MultiVoicePreviewButton(
                preview: preview,
                engine: engine,
                engineSupportsVoice: engineSupportsVoice,
                voice: preset.voice,
                text: "从前，森林里住着一只爱读书的小浣熊。"
            )
        }
    }
}

private struct MultiVoicePickerSheet: View {
    private enum GenderFilter: Int, CaseIterable, Identifiable {
        case all
        case male
        case female

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .all: "全部"
            case .male: "男声"
            case .female: "女声"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    let title: String
    let emptyTitle: String
    let selectedVoice: String
    let preferredGender: SpeechGender
    let presets: [MultiVoicePreset]
    let engine: HttpTTS?
    let engineSupportsVoice: Bool
    let onSelect: (String) -> Void

    @State private var genderFilter: GenderFilter = .all
    @State private var searchText = ""
    @StateObject private var previewBox = MultiVoicePreviewBox()

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredPresets: [MultiVoicePreset] {
        presets.filter { preset in
            switch genderFilter {
            case .all: break
            case .male: if preset.gender != .male { return false }
            case .female: if preset.gender != .female { return false }
            }
            if trimmedQuery.isEmpty { return true }
            return preset.name.localizedCaseInsensitiveContains(trimmedQuery)
                || preset.voice.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var groupedSections: [(title: String, items: [MultiVoicePreset])] {
        let items = filteredPresets
        guard genderFilter == .all else {
            return items.isEmpty ? [] : [(genderFilter.title, items)]
        }
        let male = items.filter { $0.gender == .male }
        let female = items.filter { $0.gender == .female }
        let other = items.filter { $0.gender == .unknown }
        var sections: [(String, [MultiVoicePreset])] = []
        if preferredGender == .female {
            if !female.isEmpty { sections.append(("女声（\(female.count)）", female)) }
            if !male.isEmpty { sections.append(("男声（\(male.count)）", male)) }
        } else {
            if !male.isEmpty { sections.append(("男声（\(male.count)）", male)) }
            if !female.isEmpty { sections.append(("女声（\(female.count)）", female)) }
        }
        if !other.isEmpty { sections.append(("其他（\(other.count)）", other)) }
        return sections
    }

    private var isCustomSelectedVoice: Bool {
        !selectedVoice.isEmpty && !presets.contains(where: { $0.voice == selectedVoice })
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    Picker("筛选", selection: $genderFilter) {
                        ForEach(GenderFilter.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }

                if trimmedQuery.isEmpty {
                    Section {
                        selectionRow(title: emptyTitle, subtitle: nil, voice: "", previewText: nil)
                        if isCustomSelectedVoice {
                            selectionRow(title: selectedVoice, subtitle: "当前自定义音色", voice: selectedVoice, previewText: "你好，我是当前角色。")
                        }
                    }
                }

                ForEach(groupedSections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.items) { preset in
                            selectionRow(
                                title: preset.name,
                                subtitle: nil,
                                voice: preset.voice,
                                previewText: "从前，森林里住着一只爱读书的小浣熊。"
                            )
                        }
                    }
                }

                if groupedSections.isEmpty && !trimmedQuery.isEmpty {
                    Section {
                        Text("没有匹配的音色")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                MultiVoicePreviewErrorSection(preview: previewBox.player)
            }
            .listStyle(.insetGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索音色名称")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onDisappear {
                previewBox.player.stop()
            }
        }
    }

    private func selectionRow(title: String, subtitle: String?, voice: String, previewText: String?) -> some View {
        let isSelected = selectedVoice == voice
        return HStack(spacing: 12) {
            Button {
                previewBox.player.stop()
                onSelect(voice)
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            if let previewText, !voice.isEmpty {
                MultiVoicePreviewButton(
                    preview: previewBox.player,
                    engine: engine,
                    engineSupportsVoice: engineSupportsVoice,
                    voice: voice,
                    text: previewText
                )
            }
        }
    }
}

struct MultiVoiceSettingsView: View {
    let bookKey: String
    let bookName: String
    let engine: HttpTTS?
    let onEnabledChanged: ((Bool) -> Void)?
    /// 离开页面时设置有变化则回调（阅读页据此重新开始朗读）。
    let onChange: () -> Void

    private let store = MultiVoiceStore()
    @State private var settings = MultiVoiceSettings()
    @State private var cast = MultiVoiceBookCast()
    @State private var sortedRoleNames: [String] = []
    @State private var presetsByVoice: [String: MultiVoicePreset] = [:]
    @State private var malePresetCount = 0
    @State private var femalePresetCount = 0
    @State private var missingDefaultPresetCount = 0
    @State private var loaded = false
    @State private var changed = false
    @State private var newPresetName = ""
    @State private var newPresetVoice = ""
    @State private var newPresetGender = SpeechGender.female
    @State private var confirmsClearCast = false
    @State private var llmTesting = false
    @State private var llmTestResult: String?
    @State private var voicePickerTarget: VoicePickerTarget?
    @StateObject private var previewBox = MultiVoicePreviewBox()
    @State private var confirmsExport = false
    @State private var exportDocument: MultiVoiceConfigDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var pendingImport: MultiVoiceConfigBundle?
    @State private var transferMessage: String?

    init(
        bookKey: String,
        bookName: String,
        engine: HttpTTS?,
        onEnabledChanged: ((Bool) -> Void)? = nil,
        onChange: @escaping () -> Void
    ) {
        self.bookKey = bookKey
        self.bookName = bookName
        self.engine = engine
        self.onEnabledChanged = onEnabledChanged
        self.onChange = onChange
    }

    private var engineSupportsVoice: Bool {
        engine?.url.contains("speakVoice") == true
    }

    private var presetSectionHeader: String {
        "音色库（男 \(malePresetCount) · 女 \(femalePresetCount)）"
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用多人朗读", isOn: enabledBinding)
            } footer: {
                Text(statusFooter)
            }

            Section {
                MultiVoiceSelectorRow(
                    title: "旁白",
                    valueTitle: displayVoiceName(for: settings.narratorVoice, emptyTitle: "引擎默认")
                ) {
                    presentVoicePicker(
                        id: "narrator",
                        kind: .narrator,
                        title: "旁白音色",
                        currentVoice: settings.narratorVoice,
                        emptyTitle: "引擎默认",
                        preferredGender: .male
                    )
                }
                MultiVoiceSelectorRow(
                    title: "认不出说话人的对白",
                    valueTitle: displayVoiceName(for: settings.unknownDialogueVoice, emptyTitle: "同旁白")
                ) {
                    presentVoicePicker(
                        id: "unknownDialogue",
                        kind: .unknownDialogue,
                        title: "未识别对白音色",
                        currentVoice: settings.unknownDialogueVoice,
                        emptyTitle: "同旁白",
                        preferredGender: .unknown
                    )
                }
            } header: {
                Text("旁白")
            }

            llmSection

            Section {
                if sortedRoleNames.isEmpty {
                    Text("还没有识别到角色。开启后朗读一章，这里会列出对白里出现的角色。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(sortedRoleNames, id: \.self) { name in
                    if let role = cast.roles[name] {
                        MultiVoiceRoleRow(
                            name: name,
                            role: role,
                            voiceTitle: displayVoiceName(for: role.voice, emptyTitle: "引擎默认"),
                            engine: engine,
                            engineSupportsVoice: engineSupportsVoice,
                            preview: previewBox.player,
                            genderBinding: roleBinding(name, \.gender, fallback: role.gender)
                        ) {
                            presentVoicePicker(
                                id: "role:\(name)",
                                kind: .role(name),
                                title: "\(name) 的音色",
                                currentVoice: role.voice,
                                emptyTitle: "引擎默认",
                                preferredGender: role.gender
                            )
                        }
                    }
                }
                .onDelete { offsets in
                    let names = offsets.compactMap { sortedRoleNames.indices.contains($0) ? sortedRoleNames[$0] : nil }
                    names.forEach { cast.roles.removeValue(forKey: $0) }
                    rebuildRoleOrder()
                    saveCast()
                }
                if !sortedRoleNames.isEmpty {
                    Button("清空本书角色表", systemImage: "trash", role: .destructive) { confirmsClearCast = true }
                }
            } header: {
                Text("《\(bookName)》的角色")
            } footer: {
                Text("角色和音色是自动分配的，改过的不会再被自动调整。识别靠「XX说：」这类写法，认错的角色可以左滑删除。")
            }

            Section {
                ForEach(settings.presets) { preset in
                    MultiVoicePresetRow(
                        preset: preset,
                        engine: engine,
                        engineSupportsVoice: engineSupportsVoice,
                        preview: previewBox.player
                    )
                }
                .onDelete { offsets in
                    settings.presets.remove(atOffsets: offsets)
                    rebuildPresetCaches()
                    saveSettings()
                }
                TextField("音色名称", text: $newPresetName)
                TextField("音色 ID（如 Fish Audio 的 reference_id）", text: $newPresetVoice)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("性别", selection: $newPresetGender) {
                    ForEach(SpeechGender.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Button("添加音色", systemImage: "plus") { addPreset() }
                    .disabled(newPresetVoice.trimmingCharacters(in: .whitespaces).isEmpty)
                Button(
                    missingDefaultPresetCount > 0
                        ? "补全默认音色库（新增 \(missingDefaultPresetCount) 个）"
                        : "补全默认音色库",
                    systemImage: "arrow.counterclockwise"
                ) {
                    // 保留自己加的音色，只补上默认库里缺的（新版本新增的音色也从这里补进来）。
                    let existing = Set(settings.presets.map(\.voice))
                    settings.presets += MultiVoiceSettings.fishAudioDefault.presets.filter { !existing.contains($0.voice) }
                    rebuildPresetCaches()
                    saveSettings()
                }
            } header: {
                Text(presetSectionHeader)
            } footer: {
                Text("新角色按性别从这里挑音色，尽量不重复。默认音色包含 Fish Audio 公开通用音色与热门明星音色。")
            }

            transferSection

            MultiVoicePreviewErrorSection(preview: previewBox.player)
        }
        .navigationTitle("多人朗读")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            settings = store.loadSettings()
            cast = store.loadCast(bookKey: bookKey)
            rebuildPresetCaches()
            rebuildRoleOrder()
            loaded = true
        }
        .onDisappear {
            previewBox.player.stop()
            if changed {
                changed = false
                onChange()
            }
        }
        .sheet(item: $voicePickerTarget) { target in
            MultiVoicePickerSheet(
                title: target.title,
                emptyTitle: target.emptyTitle,
                selectedVoice: target.currentVoice,
                preferredGender: target.preferredGender,
                presets: settings.presets,
                engine: engine,
                engineSupportsVoice: engineSupportsVoice
            ) { voice in
                applyPickedVoice(voice, for: target.kind)
            }
        }
        .confirmationDialog("清空本书角色表？", isPresented: $confirmsClearCast, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                cast = .init()
                rebuildRoleOrder()
                saveCast()
            }
        }
        .confirmationDialog("导出多人朗读配置", isPresented: $confirmsExport, titleVisibility: .visible) {
            Button("导出（不含 API Key）") { prepareExport(includesAPIKey: false) }
            Button("导出（含 API Key）") { prepareExport(includesAPIKey: true) }
        } message: {
            Text("API Key 属于私密信息，分享给别人时请选择不含 API Key。")
        }
        .fileExporter(
            isPresented: $showsExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: exportFilename
        ) { result in
            switch result {
            case .success: transferMessage = "已导出多人朗读配置。"
            case .failure(let error): transferMessage = "导出失败：\(error.localizedDescription)"
            }
        }
        .readingDataFileImporter(isPresented: $showsImporter, contentTypes: [.json, .plainText]) { values in
            guard let data = values.first else { return }
            do {
                pendingImport = try MultiVoiceConfigBundle.decode(data)
            } catch {
                transferMessage = "导入失败：\(error.localizedDescription)"
            }
        } onError: { error in
            transferMessage = "读取文件失败：\(error.localizedDescription)"
        }
        .confirmationDialog(
            "导入多人朗读配置",
            isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
            titleVisibility: .visible,
            presenting: pendingImport
        ) { bundle in
            if bundle.settings != nil, bundle.cast != nil {
                Button("全部导入") { applyImport(bundle, settings: true, cast: true) }
            }
            if bundle.settings != nil {
                Button("只导入旁白、音色库和大模型设置") { applyImport(bundle, settings: true, cast: false) }
            }
            if bundle.cast != nil {
                Button("只导入角色表到《\(bookName)》") { applyImport(bundle, settings: false, cast: true) }
            }
            Button("取消", role: .cancel) { pendingImport = nil }
        } message: { bundle in
            Text(importSummary(bundle))
        }
        .alert("多人朗读配置", isPresented: Binding(
            get: { transferMessage != nil },
            set: { if !$0 { transferMessage = nil } }
        )) {
            Button("好") { transferMessage = nil }
        } message: {
            Text(transferMessage ?? "")
        }
    }

    private var transferSection: some View {
        Section {
            Button("导出配置", systemImage: "square.and.arrow.up") {
                previewBox.player.stop()
                if settings.llm.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    prepareExport(includesAPIKey: false)
                } else {
                    confirmsExport = true
                }
            }
            Button("导入配置", systemImage: "square.and.arrow.down") {
                previewBox.player.stop()
                showsImporter = true
            }
        } header: {
            Text("导入 / 导出")
        } footer: {
            Text("导出文件包含旁白与未识别对白音色、音色库、大模型设置，以及《\(bookName)》的角色表。导入时音色库按音色 ID 合并，同名角色以导入的为准，本机已有的其余音色和角色会保留。")
        }
    }

    private var exportFilename: String {
        let safeName = bookName.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined()
        return safeName.isEmpty ? "多人朗读配置" : "多人朗读配置-\(safeName)"
    }

    private func prepareExport(includesAPIKey: Bool) {
        let bundle = MultiVoiceConfigBundle.make(
            settings: settings,
            cast: cast,
            bookName: bookName,
            includesAPIKey: includesAPIKey
        )
        do {
            exportDocument = MultiVoiceConfigDocument(data: try bundle.encoded())
            showsExporter = true
        } catch {
            transferMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func importSummary(_ bundle: MultiVoiceConfigBundle) -> String {
        var lines: [String] = []
        if let imported = bundle.settings {
            let male = imported.presets.filter { $0.gender == .male }.count
            let female = imported.presets.filter { $0.gender == .female }.count
            lines.append("旁白：\(imported.presetName(for: imported.narratorVoice))")
            lines.append("音色库：\(imported.presets.count) 个（男 \(male) · 女 \(female)）")
            if imported.llm.isEnabled {
                let keyNote = imported.llm.apiKey.isEmpty ? "不含 API Key，保留本机的" : "含 API Key"
                lines.append("大模型：\(imported.llm.model)（\(keyNote)）")
            }
        }
        if let importedCast = bundle.cast {
            let source = importedCast.bookName.isEmpty ? "" : "（来自《\(importedCast.bookName)》）"
            lines.append("角色表：\(importedCast.roles.count) 个角色\(source)")
        }
        return lines.joined(separator: "\n")
    }

    private func applyImport(_ bundle: MultiVoiceConfigBundle, settings importsSettings: Bool, cast importsCast: Bool) {
        pendingImport = nil
        var notes: [String] = []
        if importsSettings, let imported = bundle.settings {
            let wasEnabled = settings.isEnabled
            settings = MultiVoiceConfigMerger.merge(settings: imported, into: settings)
            rebuildPresetCaches()
            saveSettings()
            if wasEnabled != settings.isEnabled { onEnabledChanged?(settings.isEnabled) }
            notes.append("已导入旁白、音色库（共 \(settings.presets.count) 个）和大模型设置")
        }
        if importsCast, let importedCast = bundle.cast {
            cast = MultiVoiceConfigMerger.merge(cast: importedCast.roles, into: cast)
            rebuildRoleOrder()
            saveCast()
            notes.append("已导入 \(importedCast.roles.count) 个角色到《\(bookName)》")
            let missing = MultiVoiceConfigMerger.missingVoices(cast: importedCast.roles, settings: settings)
            if !missing.isEmpty {
                notes.append("有 \(missing.count) 个角色音色不在本机音色库里，可以同时导入音色库或手动添加")
            }
        }
        transferMessage = notes.isEmpty ? "没有导入任何内容。" : notes.joined(separator: "。\n") + "。"
    }

    private var llmSection: some View {
        Section {
            Toggle("用大模型识别说话人", isOn: llmBinding(\.isEnabled))
            if settings.llm.isEnabled {
                TextField("接口地址", text: llmBinding(\.baseURL))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("API Key", text: llmBinding(\.apiKey))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("模型", text: llmBinding(\.model))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(llmTesting ? "识别中…" : "用示例文本测试", systemImage: "text.bubble") { testLLM() }
                    .disabled(llmTesting || !settings.llm.isUsable)
                if let llmTestResult {
                    Text(llmTestResult)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Button("清除本书的大模型识别缓存", systemImage: "arrow.clockwise", role: .destructive) {
                    LLMSpeakerCache.shared.clear(bookKey: bookKey, config: settings.llm)
                    llmTestResult = "已清除，下次朗读会重新识别。"
                }
            }
        } header: {
            Text("大模型识别（可选）")
        } footer: {
            Text("支持 OpenAI 兼容接口，例如 DeepSeek：地址 https://api.deepseek.com/v1，模型 deepseek-chat；通义千问、Kimi、智谱等同理。每章请求一次，结果缓存在本机。朗读会先按规则开始，识别结果回来后，后面的对白自动换成更准的音色；没配置或请求失败时只用规则识别。")
        }
    }

    private static let llmSample = [
        "林风推开客栈的门，掌柜抬起头，笑眯眯地问道：“客官，住店还是打尖？”",
        "“住店。”林风把一块碎银放在柜台上，“一间上房。”",
        "楼梯口传来一阵脚步声，一个瘦小的少年跑了出来。",
        "“客官这边请。”",
        "“你到底还要瞒我多久？”一个女子的声音带着哭腔。",
        "“师妹，你听我解释……”",
        "苏晴冷冷地道：“不必了。”",
        "“天剑宗？”",
        "“是啊，听说是来找什么东西的。”"
    ]

    private func testLLM() {
        llmTesting = true
        llmTestResult = nil
        let config = settings.llm
        Task {
            defer { llmTesting = false }
            do {
                let guesses = try await LLMSpeakerAttributor.shared.attribute(
                    paragraphs: Self.llmSample, bookKey: nil, knownNames: [], config: config
                )
                let lines = LLMSpeakerPrompt.render(paragraphs: Array(Self.llmSample.enumerated()).map { ($0.offset, $0.element) }).lines
                let pieces = Self.llmSample.flatMap { DialogueSpeakerAttributor.split($0).filter(\.isDialogue).map(\.text) }
                let described = zip(lines, pieces).map { line, text in
                    let guess = guesses[line.paragraphIndex].flatMap { $0.indices.contains(line.ordinal) ? $0[line.ordinal] : nil }
                    return "“\(text)” → \(guess?.name ?? "未识别")"
                }
                llmTestResult = "接口可用。示例识别结果：\n" + described.joined(separator: "\n")
            } catch {
                llmTestResult = "失败：\(error.localizedDescription)"
            }
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { settings.isEnabled },
            set: { value in
                settings.isEnabled = value
                onEnabledChanged?(value)
                saveSettings()
            }
        )
    }

    private func llmBinding<Value>(_ keyPath: WritableKeyPath<MultiVoiceLLMConfig, Value>) -> Binding<Value> {
        Binding(
            get: { settings.llm[keyPath: keyPath] },
            set: {
                settings.llm[keyPath: keyPath] = $0
                saveSettings()
            }
        )
    }

    private var statusFooter: String {
        guard let engine else { return "多人朗读只对在线朗读引擎生效，当前用的是系统 TTS。" }
        guard engineSupportsVoice else {
            return "当前引擎「\(engine.name)」的模板没有用到 speakVoice，所有片段仍是同一个音色。需要在请求体里加上音色参数，例如 Fish Audio：\"reference_id\":{{java.get('speakVoice') ? JSON.stringify(java.get('speakVoice')) : 'null'}}"
        }
        return "按引号把正文切成旁白和对白，用「XX说：」等写法判断说话人，每个角色一个音色。请求数会比普通朗读多 2～3 倍。"
    }

    private func displayVoiceName(for voice: String, emptyTitle: String) -> String {
        guard !voice.isEmpty else { return emptyTitle }
        if let preset = presetsByVoice[voice] {
            return "\(preset.name)（\(preset.gender.title)）"
        }
        return voice
    }

    private func presentVoicePicker(
        id: String,
        kind: VoicePickerTarget.Kind,
        title: String,
        currentVoice: String,
        emptyTitle: String,
        preferredGender: SpeechGender
    ) {
        previewBox.player.stop()
        voicePickerTarget = VoicePickerTarget(
            id: id,
            kind: kind,
            title: title,
            currentVoice: currentVoice,
            emptyTitle: emptyTitle,
            preferredGender: preferredGender
        )
    }

    private func applyPickedVoice(_ voice: String, for kind: VoicePickerTarget.Kind) {
        switch kind {
        case .narrator:
            guard settings.narratorVoice != voice else { return }
            settings.narratorVoice = voice
            saveSettings()
        case .unknownDialogue:
            guard settings.unknownDialogueVoice != voice else { return }
            settings.unknownDialogueVoice = voice
            saveSettings()
        case .role(let name):
            guard var role = cast.roles[name] else { return }
            guard role.voice != voice || !role.isUserAssigned else { return }
            role.voice = voice
            role.isUserAssigned = true
            cast.roles[name] = role
            saveCast()
        }
    }

    private func rebuildRoleOrder() {
        sortedRoleNames = cast.roles
            .sorted {
                if $0.value.lineCount != $1.value.lineCount {
                    return $0.value.lineCount > $1.value.lineCount
                }
                return $0.key < $1.key
            }
            .map(\.key)
    }

    private func rebuildPresetCaches() {
        var lookup: [String: MultiVoicePreset] = [:]
        lookup.reserveCapacity(settings.presets.count)
        var male = 0
        var female = 0
        for preset in settings.presets {
            lookup[preset.voice] = preset
            if preset.gender == .male { male += 1 }
            else if preset.gender == .female { female += 1 }
        }
        presetsByVoice = lookup
        malePresetCount = male
        femalePresetCount = female
        missingDefaultPresetCount = MultiVoiceSettings.fishAudioDefault.presets.reduce(into: 0) { count, preset in
            if lookup[preset.voice] == nil { count += 1 }
        }
    }

    private func roleBinding<Value>(
        _ name: String,
        _ keyPath: WritableKeyPath<MultiVoiceBookCast.Role, Value>,
        fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { cast.roles[name]?[keyPath: keyPath] ?? fallback },
            set: {
                guard var role = cast.roles[name] else { return }
                role[keyPath: keyPath] = $0
                role.isUserAssigned = true
                cast.roles[name] = role
                saveCast()
            }
        )
    }

    private func addPreset() {
        let voice = newPresetVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voice.isEmpty else { return }
        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.presets.removeAll { $0.voice == voice }
        settings.presets.append(.init(voice: voice, name: name.isEmpty ? voice : name, gender: newPresetGender))
        newPresetName = ""
        newPresetVoice = ""
        rebuildPresetCaches()
        saveSettings()
    }

    private func saveSettings() {
        store.saveSettings(settings)
        changed = true
    }

    private func saveCast() {
        store.saveCast(cast, bookKey: bookKey)
        changed = true
    }
}

private struct MultiVoiceConfigDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
