@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

private final class IncrementalAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.legado.tts.stream-loader")
    private let contentType: String?
    private let expectedLength: Int64
    private let onError: (@Sendable (Error) -> Void)?
    private var data = Data()
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var finished = false
    private var cancelled = false
    private var failure: Error?
    private var consumeTask: Task<Void, Never>?

    init(stream: HttpTTSAudioStream, onError: (@Sendable (Error) -> Void)? = nil) {
        contentType = stream.contentType
        expectedLength = stream.expectedContentLength ?? 0
        self.onError = onError
        super.init()
        consumeTask = Task { [weak self] in
            do {
                for try await chunk in stream.chunks {
                    guard let self, !Task.isCancelled else { return }
                    self.queue.async { [weak self] in
                        self?.data.append(chunk)
                        self?.processPendingRequests()
                    }
                }
                self?.queue.async { [weak self] in
                    self?.finished = true
                    self?.processPendingRequests()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.queue.async { [weak self] in
                    guard let self, !self.cancelled else { return }
                    self.failure = error
                    self.finished = true
                    self.processPendingRequests()
                    self.onError?(error)
                }
            }
        }
    }

    deinit { consumeTask?.cancel() }

    func cancel() {
        consumeTask?.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            guard !self.finished else { return }
            self.failure = CancellationError()
            self.finished = true
            self.processPendingRequests()
        }
    }

    func install(on asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(loadingRequest)
        processPendingRequests()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        pending.removeAll { $0 === loadingRequest }
    }

    private func processPendingRequests() {
        pending.removeAll { request in
            if let info = request.contentInformationRequest {
                info.contentType = contentType.flatMap { UTType(mimeType: $0)?.identifier }
                info.contentLength = expectedLength
                info.isByteRangeAccessSupported = false
            }
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard let dataRequest = request.dataRequest else {
                if finished { request.finishLoading(); return true }
                return false
            }
            let offset = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            if offset < data.count {
                let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
                let end = min(data.count, requestedEnd)
                if end > offset { dataRequest.respond(with: data.subdata(in: offset..<end)) }
            }
            let deliveredEnd = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
            if deliveredEnd >= requestedEnd || finished {
                request.finishLoading()
                return true
            }
            return false
        }
    }
}

@MainActor
final class ReaderSpeechController: NSObject, ObservableObject, @preconcurrency AVSpeechSynthesizerDelegate, @preconcurrency AVAudioPlayerDelegate {
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var completionCount = 0
    private(set) var currentSegmentIndex = 0
    /// 当前朗读位置在正文里的 UTF-16 字符偏移（句内也会随进度推进，供边听边看及时翻页；不走 @Published 以免 120ms 刷新拖垮整个阅读页与设置弹窗）。
    private(set) var currentCharacterPosition: Int?
    private static let reconnectingMessage = "网络不稳定，正在重连…"
    private static let streamStallTimeout: TimeInterval = 8
    private static let retryBaseDelay: TimeInterval = 1
    private static let retryMaxDelay: TimeInterval = 15
    /// 连续重连超过这个时长仍未恢复，就停止朗读并提示错误（例如朗读引擎地址失效）。
    static let maxReconnectDuration: TimeInterval = 120

    private let synthesizer = AVSpeechSynthesizer()
    private let httpService = HttpTTSService()
    private var audioPlayer: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamLoader: IncrementalAudioResourceLoader?
    private var streamCompletionToken: NSObjectProtocol?
    private var streamFailedToken: NSObjectProtocol?
    private var streamWatchdogTask: Task<Void, Never>?
    private var httpTask: Task<Void, Never>?
    private var httpRetryTask: Task<Void, Never>?
    private var httpRetryAttempt = 0
    private var httpRetryStartedAt: Date?
    private var httpPlaybackGeneration = 0
    nonisolated(unsafe) private var httpNetworkMonitor: NetworkRecoveryMonitor?
    private var httpPrefetchTasks: [Task<Void, Never>] = []
    private var httpSegments: [String] = []
    /// 与 httpSegments 一一对应：每个片段用的音色（空 = 引擎默认）、所属段落下标、在正文中的 UTF-16 范围。
    private var httpVoices: [String] = []
    private var httpParagraphIndices: [Int] = []
    private var httpSourceParagraphIndices: [Int] = []
    private var httpRanges: [NSRange] = []
    private var httpSegmentIndex = 0
    private var httpEngine: HttpTTS?
    private var systemSegments: [String] = []
    private var systemSourceParagraphIndices: [Int] = []
    private var systemRanges: [NSRange] = []
    private var systemSegmentIndex = 0
    private var segmentIndexOffset = 0
    private var clipProgressTask: Task<Void, Never>?
    private var clipProgressElapsed: TimeInterval = 0
    private var clipProgressLastTick: Date?
    private var clipProgressText = ""
    private var clipProgressRange = NSRange(location: 0, length: 0)
    private var clipProgressDuration: TimeInterval = 0
    private var followsSystemRate = true
    private var speechRate = 5
    private var readByPage = false
    private var streamsHTTPAudio = true
    private var voiceIdentifier = ""
    private var continuesAcrossChapters = false
    /// 非空时启用多人朗读（还要设置里打开开关），值为本书的角色表 key。
    private var multiVoiceBookKey: String?
    private let multiVoiceStore = MultiVoiceStore()
    /// 多人朗读走连续播放队列：提前合成后面的片段，片段之间不再等网络和播放器启动。
    private var gaplessQueue: GaplessSpeechQueue?
    private var clipOutput: AudioEngineClipOutput?
    private var llmTask: Task<Void, Never>?
    /// 本次多人朗读的段落、规划前的角色表等，大模型结果回来后据此重新分配音色。
    private var multiVoiceContext: MultiVoiceContext?

    private struct MultiVoiceContext {
        var paragraphs: [String]
        var castBefore: MultiVoiceBookCast
        var settings: MultiVoiceSettings
        var bookKey: String
    }
    private var notificationTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var resumesAfterInterruption = false
    private var isChangingSystemSegment = false
    private var ignoresAudioFocus = false
    private var pausesForPhoneCalls = false
    private var mediaButtonPerNext = false
    private var bookName = ""
    private var chapterTitle = ""
    private var author = ""
    var onNextChapter: (() -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onRemoteStop: (() -> Void)?
    var onSegmentIndexChanged: ((Int) -> Void)?
    var onCharacterPositionChanged: ((Int?) -> Void)?

    private func updateSegmentIndex(_ index: Int) {
        guard currentSegmentIndex != index else { return }
        currentSegmentIndex = index
        onSegmentIndexChanged?(index)
    }

    private func updateCharacterPosition(_ position: Int?) {
        guard currentCharacterPosition != position else { return }
        currentCharacterPosition = position
        onCharacterPositionChanged?(position)
    }

    override init() {
        super.init()
        synthesizer.delegate = self
        observeAudioSession()
        installRemoteCommands()
    }

    deinit {
        httpNetworkMonitor?.stop()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        remoteCommandTargets.forEach { command, target in command.removeTarget(target) }
    }

    func toggle(text: String, continuesAcrossChapters: Bool = false) {
        if isSpeaking || isPaused {
            stop()
            return
        }
        speak(text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func toggleHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if isSpeaking || isPaused {
            stop()
            return
        }
        speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func stop(deactivatingSession: Bool = true) {
        gaplessQueue?.stop()
        gaplessQueue = nil
        llmTask?.cancel()
        llmTask = nil
        multiVoiceContext = nil
        synthesizer.stopSpeaking(at: .word)
        stopCurrentHTTPPlayback(preserveRetryState: false)
        httpPrefetchTasks.forEach { $0.cancel() }
        httpPrefetchTasks.removeAll()
        httpSegments = []
        httpVoices = []
        httpParagraphIndices = []
        httpSourceParagraphIndices = []
        httpRanges = []
        httpSegmentIndex = 0
        httpEngine = nil
        systemSegments = []
        systemSourceParagraphIndices = []
        systemRanges = []
        systemSegmentIndex = 0
        segmentIndexOffset = 0
        currentSegmentIndex = 0
        currentCharacterPosition = nil
        continuesAcrossChapters = false
        isSpeaking = false
        isPaused = false
        if errorMessage == Self.reconnectingMessage { errorMessage = nil }
        if deactivatingSession {
            updateNowPlaying()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 翻页或切章过渡时停止当前播放，保持音频会话与后台保活，避免音频引擎反复重建或通知栏闪烁。
    func stopForTransition() {
        stop(deactivatingSession: false)
    }

    func configure(
        followsSystemRate: Bool,
        speechRate: Int,
        readByPage: Bool,
        streamsHTTPAudio: Bool = true,
        voiceIdentifier: String = "",
        ignoresAudioFocus: Bool = false,
        pausesForPhoneCalls: Bool = false,
        mediaButtonPerNext: Bool = false,
        bookName: String = "",
        chapterTitle: String = "",
        author: String = "",
        multiVoiceBookKey: String? = nil
    ) {
        self.followsSystemRate = followsSystemRate
        self.speechRate = min(max(speechRate, 0), 45)
        self.readByPage = readByPage
        self.streamsHTTPAudio = streamsHTTPAudio
        self.voiceIdentifier = voiceIdentifier
        self.ignoresAudioFocus = ignoresAudioFocus
        self.pausesForPhoneCalls = pausesForPhoneCalls
        self.mediaButtonPerNext = mediaButtonPerNext
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.author = author
        self.multiVoiceBookKey = multiVoiceBookKey
        if isSpeaking || isPaused {
            updateNowPlaying()
        }
    }

    func speak(
        _ text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0,
        paragraphUTF16Offsets: [Int] = [],
        paragraphIndices: [Int] = []
    ) {
        stop(deactivatingSession: false)
        errorMessage = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        systemSegments = segments(for: text)
        guard !systemSegments.isEmpty else { return }
        systemSourceParagraphIndices = paragraphIndices.count == systemSegments.count ? paragraphIndices : []
        if !readByPage, paragraphUTF16Offsets.count == systemSegments.count {
            systemRanges = zip(paragraphUTF16Offsets, systemSegments).map { offset, segment in
                NSRange(location: offset, length: segment.utf16.count)
            }
        } else {
            systemRanges = []
        }
        systemSegmentIndex = 0
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        playCurrentSystemSegment()
    }

    func speakHTTP(
        engine: HttpTTS,
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0,
        paragraphUTF16Offsets: [Int] = [],
        paragraphIndices: [Int] = []
    ) {
        stop(deactivatingSession: false)
        errorMessage = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        httpEngine = engine
        let plan = httpPlan(for: text, persistsCast: true)
        httpSegments = plan.map(\.text)
        httpVoices = plan.map(\.voice)
        httpParagraphIndices = plan.map(\.paragraphIndex)
        httpSourceParagraphIndices = paragraphIndices
        if !readByPage, !paragraphUTF16Offsets.isEmpty {
            httpRanges = plan.map { item in
                guard paragraphUTF16Offsets.indices.contains(item.paragraphIndex) else {
                    return NSRange(location: 0, length: 0)
                }
                let base = paragraphUTF16Offsets[item.paragraphIndex]
                if item.utf16RangeInParagraph.length > 0 {
                    return NSRange(
                        location: base + item.utf16RangeInParagraph.location,
                        length: item.utf16RangeInParagraph.length
                    )
                }
                return NSRange(location: base, length: item.text.utf16.count)
            }
        } else {
            httpRanges = []
        }
        guard !httpSegments.isEmpty else { return }
        httpSegmentIndex = 0
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        isSpeaking = true
        updateNowPlaying()
        if multiVoiceContext != nil {
            startGaplessQueue(engine: engine, from: 0)
            refineSpeakersWithLLM()
        } else {
            playCurrentHTTPSegment()
            prefetchHTTP(engine: engine, items: Array(plan.dropFirst()))
        }
    }

    func prefetchHTTP(engine: HttpTTS, text: String, limit: Int = 10) {
        // 预取下一章：多人朗读时片段更碎，按片段数放宽上限；角色表不落盘，避免重复计数。
        if let settings = multiVoiceSettings(), settings.llm.isUsable, let bookKey = multiVoiceBookKey {
            // 开了大模型识别：先识别下一章的说话人（结果进缓存），再按识别后的音色预取音频。
            let paragraphs = multiVoiceParagraphs(text)
            let names = multiVoiceStore.loadCast(bookKey: bookKey).roles.keys.sorted()
            let task = Task { [weak self] in
                _ = try? await LLMSpeakerAttributor.shared.attribute(
                    paragraphs: paragraphs, bookKey: bookKey, knownNames: names, config: settings.llm
                )
                guard let self, !Task.isCancelled else { return }
                let plan = self.httpPlan(for: text, persistsCast: false)
                self.prefetchHTTP(engine: engine, items: Array(plan.prefix(max(limit * 3, 0))))
            }
            httpPrefetchTasks.append(task)
            return
        }
        let plan = httpPlan(for: text, persistsCast: false)
        let count = multiVoiceSettings() == nil ? limit : limit * 3
        prefetchHTTP(engine: engine, items: Array(plan.prefix(max(count, 0))))
    }

    private func multiVoiceSettings() -> MultiVoiceSettings? {
        guard multiVoiceBookKey != nil else { return nil }
        let settings = multiVoiceStore.loadSettings()
        return settings.isEnabled ? settings : nil
    }

    /// 普通朗读：一段一个片段、引擎默认音色；多人朗读：段内再切旁白/对白并分配音色。
    private func httpPlan(for text: String, persistsCast: Bool) -> [MultiVoicePlanner.Item] {
        guard let settings = multiVoiceSettings(), let bookKey = multiVoiceBookKey else {
            return segments(for: text).enumerated().map {
                .init(text: $0.element, voice: "", paragraphIndex: $0.offset, speaker: nil)
            }
        }
        let paragraphs = multiVoiceParagraphs(text)
        // 大模型已经识别过的段落直接用缓存结果，其余段落用规则识别。
        let guesses = settings.llm.isUsable
            ? LLMSpeakerCache.shared.lookup(paragraphs: paragraphs, bookKey: bookKey, config: settings.llm).guesses
            : [:]
        var cast = multiVoiceStore.loadCast(bookKey: bookKey)
        if persistsCast {
            multiVoiceContext = .init(paragraphs: paragraphs, castBefore: cast, settings: settings, bookKey: bookKey)
        }
        let plan = MultiVoicePlanner.plan(paragraphs: paragraphs, settings: settings, cast: &cast, guesses: guesses)
        if persistsCast { multiVoiceStore.saveCast(cast, bookKey: bookKey) }
        // 按页朗读时阅读页不按段落高亮，下标只用于区分片段。
        return readByPage ? plan.map { var item = $0; item.paragraphIndex = 0; return item } : plan
    }

    private func multiVoiceParagraphs(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 后台请求大模型识别本章说话人；回来后只改还没合成的片段的音色。
    private func refineSpeakersWithLLM() {
        guard let context = multiVoiceContext, context.settings.llm.isUsable else { return }
        let cached = LLMSpeakerCache.shared.lookup(
            paragraphs: context.paragraphs, bookKey: context.bookKey, config: context.settings.llm
        )
        guard cached.missing > 0 else { return }
        let names = context.castBefore.roles.keys.sorted()
        llmTask = Task { [weak self] in
            guard let guesses = try? await LLMSpeakerAttributor.shared.attribute(
                paragraphs: context.paragraphs, bookKey: context.bookKey, knownNames: names, config: context.settings.llm
            ) else { return }
            self?.applyLLMGuesses(guesses, paragraphs: context.paragraphs)
        }
    }

    private func applyLLMGuesses(_ guesses: SpeakerGuesses, paragraphs: [String]) {
        guard let context = multiVoiceContext, context.paragraphs == paragraphs else { return }
        var cast = context.castBefore
        let plan = MultiVoicePlanner.plan(
            paragraphs: context.paragraphs, settings: context.settings, cast: &cast, guesses: guesses
        )
        guard plan.count == httpVoices.count else { return }
        multiVoiceStore.saveCast(cast, bookKey: context.bookKey)
        let voices = plan.map(\.voice)
        guard voices != httpVoices else { return }
        httpVoices = voices
        gaplessQueue?.invalidateUnscheduled()
    }

    private func startGaplessQueue(engine: HttpTTS, from index: Int) {
        gaplessQueue?.stop()
        let output = clipOutput ?? AudioEngineClipOutput()
        clipOutput = output
        output.onConfigurationChange = { [weak self] in self?.restartGaplessAfterConfigurationChange() }
        let rate = speechRate + 5
        let service = httpService
        let queue = GaplessSpeechQueue(
            count: httpSegments.count,
            pauses: GaplessSpeechQueue.pauses(paragraphIndices: httpParagraphIndices),
            output: output
        ) { [weak self] index in
            guard let request = await self?.clipRequest(at: index) else { throw CancellationError() }
            return try await service.audio(engine: engine, text: request.text, speechRate: rate, voice: request.voice).data
        }
        queue.onClipStartWithDuration = { [weak self] index, voicedDuration in
            self?.gaplessClipStarted(index, voicedDuration: voicedDuration)
        }
        queue.onFinish = { [weak self] in self?.finishNaturally() }
        queue.onWaitingForNetworkChange = { [weak self] waiting in
            guard let self else { return }
            if waiting {
                self.errorMessage = Self.reconnectingMessage
            } else if self.errorMessage == Self.reconnectingMessage {
                self.errorMessage = nil
            }
        }
        queue.onError = { [weak self] error in
            self?.errorMessage = error.localizedDescription
            self?.stop()
        }
        gaplessQueue = queue
        isSpeaking = true
        isPaused = false
        gaplessClipStarted(index, voicedDuration: nil)
        queue.start(from: index)
        updateNowPlaying()
    }

    private func clipRequest(at index: Int) -> (text: String, voice: String)? {
        guard httpSegments.indices.contains(index) else { return nil }
        return (httpSegments[index], httpVoices.indices.contains(index) ? httpVoices[index] : "")
    }

    private func resolvedHTTPParagraphIndex(for segmentIndex: Int) -> Int {
        let local = httpParagraphIndices.indices.contains(segmentIndex) ? httpParagraphIndices[segmentIndex] : segmentIndex
        if httpSourceParagraphIndices.indices.contains(local) {
            return httpSourceParagraphIndices[local]
        }
        return segmentIndexOffset + local
    }

    private func gaplessClipStarted(_ index: Int, voicedDuration: TimeInterval?) {
        httpSegmentIndex = index
        let nextSegment = resolvedHTTPParagraphIndex(for: index)
        if httpRanges.indices.contains(index), httpRanges[index].length > 0 {
            let range = httpRanges[index]
            updateCharacterPosition(range.location)
            if let voicedDuration, voicedDuration > 0, httpSegments.indices.contains(index) {
                startProgressTicker(text: httpSegments[index], range: range, duration: voicedDuration)
            } else {
                stopProgressTicker()
            }
        } else {
            stopProgressTicker()
        }
        updateSegmentIndex(nextSegment)
    }

    private func restartGapless(at index: Int) {
        guard let engine = httpEngine, gaplessQueue != nil else { return }
        activateAudioSession()
        startGaplessQueue(engine: engine, from: index)
    }

    /// 插拔耳机等导致音频引擎重建后，从当前片段重新排队，保持原来的暂停状态。
    private func restartGaplessAfterConfigurationChange() {
        guard gaplessQueue != nil else { return }
        let wasPaused = isPaused
        restartGapless(at: httpSegmentIndex)
        if wasPaused { pausePlayback() }
    }

    func pauseOrResume(text: String, continuesAcrossChapters: Bool = false) {
        if isPaused {
            resumePlayback()
        } else if isSpeaking {
            pausePlayback()
        } else {
            speak(text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    func pauseOrResumeHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if audioPlayer != nil || streamPlayer != nil || gaplessQueue != nil {
            pauseOrResume(text: text, continuesAcrossChapters: continuesAcrossChapters)
        } else if isSpeaking {
            pausePlayback()
        } else if isPaused, httpEngine != nil {
            resumePlayback()
        } else {
            speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    private func segments(for text: String) -> [String] {
        let values = readByPage ? [text] : text.components(separatedBy: .newlines)
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: ignoresAudioFocus ? [.mixWithOthers] : [])
        try? session.setActive(true)
    }

    private func pausePlayback() {
        if let gaplessQueue, !gaplessQueue.isPaused {
            gaplessQueue.pause()
        } else if let audioPlayer, audioPlayer.isPlaying {
            audioPlayer.pause()
        } else if let streamPlayer {
            streamPlayer.pause()
        } else if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        } else if httpTask != nil || httpRetryTask != nil || isSpeaking {
            stopCurrentHTTPPlayback(preserveRetryState: false)
        } else {
            return
        }
        if errorMessage == Self.reconnectingMessage { errorMessage = nil }
        isPaused = true
        isSpeaking = false
        pauseProgressTicker()
        updateNowPlaying()
    }

    private func resumePlayback() {
        activateAudioSession()
        if let gaplessQueue {
            gaplessQueue.resume()
            isSpeaking = true
        } else if let audioPlayer {
            isSpeaking = audioPlayer.play()
        } else if let streamPlayer {
            streamPlayer.play()
            isSpeaking = true
        } else if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isSpeaking = true
        } else if httpEngine != nil, httpSegments.indices.contains(httpSegmentIndex) {
            isSpeaking = true
            httpRetryAttempt = 0
            playCurrentHTTPSegment()
        } else {
            return
        }
        isPaused = false
        resumeProgressTicker()
        updateNowPlaying()
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.handleAudioInterruption(type: type, options: options) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in self?.handleRouteChange(reason: reason) }
        })
    }

    private func handleAudioInterruption(type raw: UInt?, options rawOptions: UInt) {
        guard let raw,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            resumesAfterInterruption = isSpeaking
            if isSpeaking { pausePlayback() }
        case .ended:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if resumesAfterInterruption, options.contains(.shouldResume) { resumePlayback() }
            resumesAfterInterruption = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reason raw: UInt?) {
        guard let raw,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        if isSpeaking { pausePlayback() }
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        addRemoteTarget(center.playCommand) { $0.resumePlayback() }
        addRemoteTarget(center.pauseCommand) { $0.pausePlayback() }
        addRemoteTarget(center.togglePlayPauseCommand) { controller in
            controller.isPaused ? controller.resumePlayback() : controller.pausePlayback()
        }
        addRemoteTarget(center.stopCommand) { controller in
            controller.stop()
            controller.onRemoteStop?()
        }
        addRemoteTarget(center.nextTrackCommand) { $0.skipForward(usesChapterPreference: true) }
        addRemoteTarget(center.previousTrackCommand) { $0.skipBackward(usesChapterPreference: true) }
    }

    private func addRemoteTarget(_ command: MPRemoteCommand, action: @escaping @MainActor (ReaderSpeechController) -> Void) {
        let target = command.addTarget { [weak self] _ in
            guard self != nil else { return .noSuchContent }
            Task { @MainActor [weak self] in
                guard let self else { return }
                action(self)
            }
            return .success
        }
        remoteCommandTargets.append((command, target))
    }

    func nextSegment() {
        guard isSpeaking || isPaused else { return }
        skipForward(usesChapterPreference: false)
    }

    func previousSegment() {
        guard isSpeaking || isPaused else { return }
        skipBackward(usesChapterPreference: false)
    }

    private func playCurrentSystemSegment() {
        guard systemSegments.indices.contains(systemSegmentIndex) else {
            finishNaturally()
            return
        }
        let utterance = AVSpeechUtterance(string: systemSegments[systemSegmentIndex])
        utterance.voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        let multiplier = followsSystemRate ? 1 : Float(speechRate + 5) / 10
        utterance.rate = min(
            max(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        utterance.pitchMultiplier = 1
        synthesizer.speak(utterance)
        isSpeaking = true
        isPaused = false
        if systemRanges.indices.contains(systemSegmentIndex), systemRanges[systemSegmentIndex].length > 0 {
            updateCharacterPosition(systemRanges[systemSegmentIndex].location)
        }
        let nextSegment = systemSourceParagraphIndices.indices.contains(systemSegmentIndex)
            ? systemSourceParagraphIndices[systemSegmentIndex]
            : (segmentIndexOffset + systemSegmentIndex)
        updateSegmentIndex(nextSegment)
        updateNowPlaying()
    }

    private func skipForward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onNextChapter?()
        } else if httpEngine != nil, httpSegmentIndex + 1 < httpSegments.count {
            if gaplessQueue != nil {
                restartGapless(at: httpSegmentIndex + 1)
                return
            }
            stopCurrentHTTPPlayback()
            httpSegmentIndex += 1
            playCurrentHTTPSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex + 1 < systemSegments.count {
            changeSystemSegment(to: systemSegmentIndex + 1)
        } else {
            onNextChapter?()
        }
    }

    private func skipBackward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onPreviousChapter?()
        } else if httpEngine != nil, httpSegmentIndex > 0 {
            if gaplessQueue != nil {
                restartGapless(at: httpSegmentIndex - 1)
                return
            }
            stopCurrentHTTPPlayback()
            httpSegmentIndex -= 1
            playCurrentHTTPSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex > 0 {
            changeSystemSegment(to: systemSegmentIndex - 1)
        } else {
            onPreviousChapter?()
        }
    }

    private func stopCurrentHTTPPlayback(preserveRetryState: Bool = false) {
        httpPlaybackGeneration &+= 1
        stopProgressTicker()
        streamWatchdogTask?.cancel()
        streamWatchdogTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        removeStreamObservers()
        httpTask?.cancel()
        httpTask = nil
        if !preserveRetryState {
            clearSingleVoiceNetworkRecovery()
        }
    }

    private func removeStreamObservers() {
        if let streamCompletionToken {
            NotificationCenter.default.removeObserver(streamCompletionToken)
            self.streamCompletionToken = nil
        }
        if let streamFailedToken {
            NotificationCenter.default.removeObserver(streamFailedToken)
            self.streamFailedToken = nil
        }
    }

    private func clearSingleVoiceNetworkRecovery() {
        httpRetryTask?.cancel()
        httpRetryTask = nil
        httpRetryAttempt = 0
        httpRetryStartedAt = nil
        httpNetworkMonitor?.stop()
        httpNetworkMonitor = nil
        if errorMessage == Self.reconnectingMessage {
            errorMessage = nil
        }
    }

    private func changeSystemSegment(to index: Int) {
        isChangingSystemSegment = true
        synthesizer.stopSpeaking(at: .immediate)
        systemSegmentIndex = index
        playCurrentSystemSegment()
        DispatchQueue.main.async { [weak self] in self?.isChangingSystemSegment = false }
    }

    private func updateNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        guard isSpeaking || isPaused else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyAlbumTitle: bookName,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyPlaybackRate: isSpeaking ? 1 : 0
        ]
        center.playbackState = isSpeaking ? .playing : .paused
    }

    private func playCurrentHTTPSegment(forceBuffered: Bool = false, resetConnectionsFirst: Bool = false) {
        guard let engine = httpEngine, httpSegments.indices.contains(httpSegmentIndex) else {
            stop()
            return
        }
        stopCurrentHTTPPlayback(preserveRetryState: true)
        let generation = httpPlaybackGeneration
        let text = httpSegments[httpSegmentIndex]
        let voice = httpVoices.indices.contains(httpSegmentIndex) ? httpVoices[httpSegmentIndex] : ""
        if httpRanges.indices.contains(httpSegmentIndex), httpRanges[httpSegmentIndex].length > 0 {
            updateCharacterPosition(httpRanges[httpSegmentIndex].location)
        }
        updateSegmentIndex(resolvedHTTPParagraphIndex(for: httpSegmentIndex))
        let rate = speechRate + 5
        let useStream = streamsHTTPAudio && !forceBuffered
        httpTask = Task { [weak self] in
            guard let self else { return }
            do {
                if resetConnectionsFirst {
                    await self.httpService.resetConnections()
                    try Task.checkCancellation()
                }
                if useStream {
                    let stream = try await httpService.audioStream(engine: engine, text: text, speechRate: rate, voice: voice)
                    try Task.checkCancellation()
                    guard generation == self.httpPlaybackGeneration else { return }
                    if stream.isIncremental, stream.expectedContentLength ?? 0 > 0 {
                        playIncrementalHTTPStream(stream, generation: generation)
                    } else {
                        var data = Data()
                        for try await chunk in stream.chunks {
                            try Task.checkCancellation()
                            data.append(chunk)
                        }
                        try Task.checkCancellation()
                        guard generation == self.httpPlaybackGeneration else { return }
                        try playBufferedHTTPAudio(data)
                        clearSingleVoiceNetworkRecovery()
                    }
                } else {
                    let audio = try await httpService.audio(engine: engine, text: text, speechRate: rate, voice: voice)
                    try Task.checkCancellation()
                    guard generation == self.httpPlaybackGeneration else { return }
                    try playBufferedHTTPAudio(audio.data)
                    clearSingleVoiceNetworkRecovery()
                }
                isPaused = false
                updateNowPlaying()
                if !isSpeaking { throw CocoaError(.fileReadCorruptFile) }
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.httpPlaybackGeneration, !Task.isCancelled else { return }
                if NetworkErrorClassifier.isNetworkError(error) || NetworkErrorClassifier.isSessionResetCancellation(error) {
                    scheduleSingleVoiceNetworkRetry(forceBuffered: forceBuffered, resetConnectionsFirst: false)
                } else {
                    errorMessage = error.localizedDescription
                    stop()
                }
            }
        }
    }

    private func playBufferedHTTPAudio(_ data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        audioPlayer = player
        isSpeaking = player.play()
        if isSpeaking, httpRanges.indices.contains(httpSegmentIndex), httpRanges[httpSegmentIndex].length > 0,
           httpSegments.indices.contains(httpSegmentIndex), player.duration > 0 {
            startProgressTicker(
                text: httpSegments[httpSegmentIndex],
                range: httpRanges[httpSegmentIndex],
                duration: player.duration
            )
        }
    }

    private func playIncrementalHTTPStream(_ stream: HttpTTSAudioStream, generation: Int) {
        let url = URL(string: "legado-tts-stream://audio/\(UUID().uuidString)")!
        let asset = AVURLAsset(url: url)
        let loader = IncrementalAudioResourceLoader(stream: stream) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.httpPlaybackGeneration == generation, !self.isPaused else { return }
                if NetworkErrorClassifier.isNetworkError(error) || NetworkErrorClassifier.isSessionResetCancellation(error) {
                    self.handleStreamStallOrFailure(generation: generation)
                } else {
                    self.errorMessage = error.localizedDescription
                    self.stop()
                }
            }
        }
        loader.install(on: asset)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        streamLoader = loader
        streamPlayer = player
        streamCompletionToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.incrementalPlayerDidFinish(generation: generation) }
        }
        streamFailedToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let userError = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.httpPlaybackGeneration == generation, !self.isPaused else { return }
                let error = userError ?? self.streamPlayer?.currentItem?.error
                if let error, !NetworkErrorClassifier.isNetworkError(error), !NetworkErrorClassifier.isSessionResetCancellation(error) {
                    self.errorMessage = error.localizedDescription
                    self.stop()
                } else {
                    self.handleStreamStallOrFailure(generation: generation)
                }
            }
        }
        player.play()
        isSpeaking = true
        startStreamWatchdog(player: player, item: item, generation: generation)
        if httpRanges.indices.contains(httpSegmentIndex), httpRanges[httpSegmentIndex].length > 0,
           httpSegments.indices.contains(httpSegmentIndex) {
            startProgressTicker(
                text: httpSegments[httpSegmentIndex],
                range: httpRanges[httpSegmentIndex],
                duration: 0
            )
        }
    }

    /// 监控流式播放进度：若连续 8 秒无推进或播放项失败，则中断当前流并降级为整段缓冲重连。
    private func startStreamWatchdog(player: AVPlayer, item: AVPlayerItem, generation: Int) {
        streamWatchdogTask?.cancel()
        streamWatchdogTask = Task { [weak self] in
            var lastObservedSeconds = -1.0
            var lastProgressAt = Date()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.httpPlaybackGeneration == generation else { return }
                if self.isPaused {
                    lastProgressAt = Date()
                    continue
                }
                if item.status == .failed {
                    if let error = item.error,
                       !NetworkErrorClassifier.isNetworkError(error),
                       !NetworkErrorClassifier.isSessionResetCancellation(error) {
                        self.errorMessage = error.localizedDescription
                        self.stop()
                    } else {
                        self.handleStreamStallOrFailure(generation: generation)
                    }
                    return
                }
                let seconds = player.currentTime().seconds
                if seconds.isFinite, seconds > lastObservedSeconds + 0.05 {
                    lastObservedSeconds = seconds
                    lastProgressAt = Date()
                    self.clearSingleVoiceNetworkRecovery()
                } else if Date().timeIntervalSince(lastProgressAt) >= Self.streamStallTimeout {
                    self.handleStreamStallOrFailure(generation: generation)
                    return
                }
            }
        }
    }

    private func handleStreamStallOrFailure(generation: Int) {
        guard generation == httpPlaybackGeneration, isSpeaking, !isPaused, httpEngine != nil else { return }
        stopCurrentHTTPPlayback(preserveRetryState: true)
        scheduleSingleVoiceNetworkRetry(forceBuffered: true, resetConnectionsFirst: true)
    }

    private func scheduleSingleVoiceNetworkRetry(forceBuffered: Bool, resetConnectionsFirst: Bool) {
        guard isSpeaking, !isPaused, httpEngine != nil else { return }
        httpRetryTask?.cancel()
        let startedAt = httpRetryStartedAt ?? Date()
        httpRetryStartedAt = startedAt
        if Date().timeIntervalSince(startedAt) >= Self.maxReconnectDuration {
            stop()
            errorMessage = "网络长时间无法连接朗读引擎，已停止朗读，请检查网络或朗读引擎后重试"
            return
        }
        errorMessage = Self.reconnectingMessage
        let delay = min(Self.retryBaseDelay * pow(2.0, Double(httpRetryAttempt)), Self.retryMaxDelay)
        httpRetryAttempt += 1
        let generation = httpPlaybackGeneration
        if httpNetworkMonitor == nil {
            let monitor = NetworkRecoveryMonitor()
            httpNetworkMonitor = monitor
            monitor.start { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleSingleVoiceNetworkRecovered(forceBuffered: forceBuffered)
                }
            }
        }
        httpRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  generation == self.httpPlaybackGeneration,
                  self.isSpeaking,
                  !self.isPaused,
                  self.httpEngine != nil else { return }
            self.httpRetryTask = nil
            self.playCurrentHTTPSegment(forceBuffered: forceBuffered, resetConnectionsFirst: resetConnectionsFirst)
        }
    }

    private func handleSingleVoiceNetworkRecovered(forceBuffered: Bool) {
        guard httpRetryTask != nil, isSpeaking, !isPaused, httpEngine != nil else { return }
        httpRetryTask?.cancel()
        httpRetryTask = nil
        httpRetryAttempt = 0
        playCurrentHTTPSegment(forceBuffered: forceBuffered, resetConnectionsFirst: true)
    }

    private func startProgressTicker(text: String, range: NSRange, duration: TimeInterval) {
        stopProgressTicker()
        clipProgressText = text
        clipProgressRange = range
        clipProgressDuration = duration
        clipProgressElapsed = 0
        clipProgressLastTick = Date()
        clipProgressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self, !Task.isCancelled else { return }
                self.advanceClipProgress()
            }
        }
    }

    private func pauseProgressTicker() {
        if let last = clipProgressLastTick {
            clipProgressElapsed += Date().timeIntervalSince(last)
            clipProgressLastTick = nil
        }
    }

    private func resumeProgressTicker() {
        if clipProgressTask != nil, clipProgressLastTick == nil {
            clipProgressLastTick = Date()
        }
    }

    private func stopProgressTicker() {
        clipProgressTask?.cancel()
        clipProgressTask = nil
        clipProgressLastTick = nil
        clipProgressElapsed = 0
        clipProgressDuration = 0
    }

    private func advanceClipProgress() {
        guard isSpeaking, !isPaused, clipProgressRange.length > 0 else { return }
        let fraction: Double
        if let player = audioPlayer, player.duration > 0 {
            fraction = (player.currentTime + 0.15) / player.duration
        } else if let player = streamPlayer, let item = player.currentItem,
                  item.duration.isNumeric, item.duration.seconds > 0 {
            fraction = (player.currentTime().seconds + 0.15) / item.duration.seconds
        } else if clipProgressDuration > 0 {
            let now = Date()
            if let last = clipProgressLastTick {
                clipProgressElapsed += now.timeIntervalSince(last)
            }
            clipProgressLastTick = now
            fraction = (clipProgressElapsed + 0.15) / clipProgressDuration
        } else {
            return
        }
        let position = SpeechProgressEstimator.contentPosition(
            text: clipProgressText,
            utf16Range: clipProgressRange,
            fraction: min(max(fraction, 0), 1)
        )
        updateCharacterPosition(position)
    }

    private func incrementalPlayerDidFinish(generation: Int) {
        guard generation == httpPlaybackGeneration else { return }
        stopCurrentHTTPPlayback(preserveRetryState: false)
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count { playCurrentHTTPSegment() }
        else { finishNaturally() }
    }

    private func prefetchHTTP(engine: HttpTTS, items: [MultiVoicePlanner.Item]) {
        guard !items.isEmpty else { return }
        let rate = speechRate + 5
        let task = Task { [weak self] in
            guard let self else { return }
            for item in items {
                guard !Task.isCancelled else { return }
                do {
                    _ = try await self.httpService.audio(
                        engine: engine,
                        text: item.text,
                        speechRate: rate,
                        voice: item.voice,
                        resetsConnectionsOnFailure: false
                    )
                } catch is CancellationError {
                    return
                } catch {
                    if NetworkErrorClassifier.isNetworkError(error) { return }
                }
            }
        }
        httpPrefetchTasks.append(task)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        audioPlayer = nil
        guard flag else {
            errorMessage = "HTTP TTS 音频播放失败"
            stop()
            return
        }
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count {
            playCurrentHTTPSegment()
        } else {
            finishNaturally()
        }
    }

    private func finishNaturally() {
        let shouldContinue = continuesAcrossChapters
        stop(deactivatingSession: !shouldContinue)
        if shouldContinue { completionCount += 1 }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        guard !isChangingSystemSegment,
              systemRanges.indices.contains(systemSegmentIndex) else { return }
        let base = systemRanges[systemSegmentIndex]
        guard base.length > 0 else { return }
        let pos = base.location + min(characterRange.location, max(base.length - 1, 0))
        updateCharacterPosition(pos)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard !isChangingSystemSegment else { return }
        systemSegmentIndex += 1
        if systemSegmentIndex < systemSegments.count { playCurrentSystemSegment() }
        else { finishNaturally() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard !isChangingSystemSegment else { return }
        guard !synthesizer.isSpeaking else { return }
        isSpeaking = false
        isPaused = false
        updateNowPlaying()
    }
}
