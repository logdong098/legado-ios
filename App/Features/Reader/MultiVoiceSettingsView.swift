import AVFoundation
import SwiftUI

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

struct MultiVoiceSettingsView: View {
    let bookKey: String
    let bookName: String
    let engine: HttpTTS?
    /// 离开页面时设置有变化则回调（阅读页据此重新开始朗读）。
    let onChange: () -> Void

    private let store = MultiVoiceStore()
    @State private var settings = MultiVoiceSettings()
    @State private var cast = MultiVoiceBookCast()
    @State private var loaded = false
    @State private var changed = false
    @State private var newPresetName = ""
    @State private var newPresetVoice = ""
    @State private var newPresetGender = SpeechGender.female
    @State private var confirmsClearCast = false
    @State private var llmTesting = false
    @State private var llmTestResult: String?
    @StateObject private var preview = MultiVoicePreviewPlayer()

    private var engineSupportsVoice: Bool {
        engine?.url.contains("speakVoice") == true
    }

    private var sortedRoles: [(name: String, role: MultiVoiceBookCast.Role)] {
        cast.roles.map { ($0.key, $0.value) }
            .sorted { $0.role.lineCount != $1.role.lineCount ? $0.role.lineCount > $1.role.lineCount : $0.name < $1.name }
    }

    private var missingDefaultPresetCount: Int {
        let existing = Set(settings.presets.map(\.voice))
        return MultiVoiceSettings.fishAudioDefault.presets.filter { !existing.contains($0.voice) }.count
    }

    private var presetSectionHeader: String {
        let male = settings.presets.filter { $0.gender == .male }.count
        let female = settings.presets.filter { $0.gender == .female }.count
        return "音色库（男 \(male) · 女 \(female)）"
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用多人朗读", isOn: settingsBinding(\.isEnabled))
            } footer: {
                Text(statusFooter)
            }

            Section {
                voicePicker("旁白", selection: settingsBinding(\.narratorVoice), emptyTitle: "引擎默认")
                voicePicker("认不出说话人的对白", selection: settingsBinding(\.unknownDialogueVoice), emptyTitle: "同旁白")
            } header: {
                Text("旁白")
            }

            llmSection

            Section {
                if sortedRoles.isEmpty {
                    Text("还没有识别到角色。开启后朗读一章，这里会列出对白里出现的角色。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(sortedRoles, id: \.name) { item in
                    roleRow(name: item.name, role: item.role)
                }
                .onDelete { offsets in
                    let names = offsets.map { sortedRoles[$0].name }
                    names.forEach { cast.roles.removeValue(forKey: $0) }
                    saveCast()
                }
                if !cast.roles.isEmpty {
                    Button("清空本书角色表", systemImage: "trash", role: .destructive) { confirmsClearCast = true }
                }
            } header: {
                Text("《\(bookName)》的角色")
            } footer: {
                Text("角色和音色是自动分配的，改过的不会再被自动调整。识别靠「XX说：」这类写法，认错的角色可以左滑删除。")
            }

            Section {
                ForEach(settings.presets) { preset in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                            Text("\(preset.gender.title) · \(preset.voice)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        previewButton(voice: preset.voice)
                    }
                }
                .onDelete { offsets in
                    settings.presets.remove(atOffsets: offsets)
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
                    saveSettings()
                }
            } header: {
                Text(presetSectionHeader)
            } footer: {
                Text("新角色按性别从这里挑音色，尽量不重复。默认音色包含 Fish Audio 公开通用音色与热门明星音色。")
            }

            if let error = preview.errorMessage {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("多人朗读")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            settings = store.loadSettings()
            cast = store.loadCast(bookKey: bookKey)
            loaded = true
        }
        .onDisappear {
            preview.stop()
            if changed {
                changed = false
                onChange()
            }
        }
        .confirmationDialog("清空本书角色表？", isPresented: $confirmsClearCast, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                cast = .init()
                saveCast()
            }
        }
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

    @ViewBuilder
    private func roleRow(name: String, role: MultiVoiceBookCast.Role) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).font(.headline)
                Text("\(role.lineCount) 句").font(.caption).foregroundStyle(.secondary)
                Spacer()
                previewButton(voice: role.voice, text: "我是\(name)。")
            }
            Picker("性别", selection: roleBinding(name, \.gender, fallback: role.gender)) {
                ForEach(SpeechGender.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            voicePicker("音色", selection: roleBinding(name, \.voice, fallback: role.voice), emptyTitle: "引擎默认")
        }
        .padding(.vertical, 2)
    }

    private func voicePicker(_ title: String, selection: Binding<String>, emptyTitle: String) -> some View {
        Picker(title, selection: selection) {
            Text(emptyTitle).tag("")
            ForEach(settings.presets) { preset in
                Text("\(preset.name)（\(preset.gender.title)）").tag(preset.voice)
            }
            let current = selection.wrappedValue
            if !current.isEmpty, !settings.presets.contains(where: { $0.voice == current }) {
                Text(current).tag(current)
            }
        }
    }

    @ViewBuilder
    private func previewButton(voice: String, text: String = "从前，森林里住着一只爱读书的小浣熊。") -> some View {
        if let engine, engineSupportsVoice {
            Button {
                preview.toggle(engine: engine, voice: voice, text: text)
            } label: {
                Image(systemName: preview.playingVoice == voice ? "stop.circle" : "play.circle")
            }
            .buttonStyle(.borderless)
        }
    }

    private func settingsBinding<Value>(_ keyPath: WritableKeyPath<MultiVoiceSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: {
                settings[keyPath: keyPath] = $0
                saveSettings()
            }
        )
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
