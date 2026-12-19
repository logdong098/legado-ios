@preconcurrency import AVFoundation
import Foundation

/// 把在线 TTS 返回的音频解码成统一格式的 PCM，并裁掉首尾静音，方便一段接一段无缝播放。
public enum SpeechAudioProcessor {
    nonisolated(unsafe) public static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 44_100,
        channels: 1,
        interleaved: false
    )!

    public enum ProcessingError: Error, LocalizedError {
        case unreadableAudio
        case conversionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unreadableAudio: "无法解码朗读音频"
            case let .conversionFailed(reason): "朗读音频转换失败：\(reason)"
            }
        }
    }

    /// 解码 → 转成 44.1k 单声道 → 裁掉首尾静音 → 末尾补上固定停顿。
    public static func prepare(
        _ data: Data,
        trailingPause: TimeInterval,
        leadPad: TimeInterval = 0.03,
        tailPad: TimeInterval = 0.06
    ) throws -> AVAudioPCMBuffer {
        let decoded = try decode(data)
        let samples = Array(UnsafeBufferPointer(start: decoded.floatChannelData![0], count: Int(decoded.frameLength)))
        let rate = outputFormat.sampleRate
        let voiced = voicedRange(in: samples, sampleRate: rate) ?? 0..<0
        let lead = Int(leadPad * rate), tail = Int(tailPad * rate)
        let start = max(voiced.lowerBound - lead, 0)
        let end = voiced.isEmpty ? 0 : min(voiced.upperBound + tail, samples.count)
        let pause = Int(max(trailingPause, 0) * rate)
        let total = max(end - start, 0) + pause
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(max(total, 1))) else {
            throw ProcessingError.unreadableAudio
        }
        output.frameLength = AVAudioFrameCount(total)
        let target = output.floatChannelData![0]
        if end > start {
            samples[start..<end].withUnsafeBufferPointer { source in
                target.update(from: source.baseAddress!, count: end - start)
            }
        }
        (target + max(end - start, 0)).initialize(repeating: 0, count: pause)
        return output
    }

    /// 有声部分的采样范围：按 10ms 窗口取峰值，超过阈值（约 -40dB）算有声。
    public static func voicedRange(in samples: [Float], sampleRate: Double, threshold: Float = 0.01) -> Range<Int>? {
        let window = max(Int(sampleRate * 0.01), 1)
        func isVoiced(_ windowStart: Int) -> Bool {
            let end = min(windowStart + window, samples.count)
            var peak: Float = 0
            for index in windowStart..<end { peak = max(peak, abs(samples[index])) }
            return peak >= threshold
        }
        let windows = stride(from: 0, to: samples.count, by: window)
        guard let first = windows.first(where: isVoiced),
              let last = windows.reversed().first(where: isVoiced) else { return nil }
        return first..<min(last + window, samples.count)
    }

    public static func decode(_ data: Data) throws -> AVAudioPCMBuffer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("legado-tts-\(UUID().uuidString).\(fileExtension(for: data))")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw ProcessingError.unreadableAudio }
        let capacity = AVAudioFrameCount(max(file.length, 1)) + 4_096
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            throw ProcessingError.unreadableAudio
        }
        try file.read(into: input)
        if input.format == outputFormat { return input }
        guard let converter = AVAudioConverter(from: input.format, to: outputFormat) else {
            throw ProcessingError.conversionFailed("不支持的音频格式 \(input.format)")
        }
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 4_096
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw ProcessingError.unreadableAudio
        }
        let feeder = ConverterFeeder(buffer: input)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            feeder.next(status)
        }
        if status == .error {
            throw ProcessingError.conversionFailed(conversionError?.localizedDescription ?? "未知错误")
        }
        return output
    }

    /// 按文件头猜扩展名，AVAudioFile 依赖扩展名识别格式。
    static func fileExtension(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        func starts(_ prefix: String) -> Bool { bytes.starts(with: Array(prefix.utf8)) }
        if starts("RIFF") { return "wav" }
        if starts("fLaC") { return "flac" }
        if starts("OggS") { return "ogg" }
        if starts("FORM") { return "aiff" }
        if bytes.count >= 8, Array(bytes[4..<8]) == Array("ftyp".utf8) { return "m4a" }
        return "mp3"
    }

    private final class ConverterFeeder: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?

        init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer else {
                status.pointee = .endOfStream
                return nil
            }
            self.buffer = nil
            status.pointee = .haveData
            return buffer
        }
    }
}

/// 播放输出；测试里可以换成假的。
@MainActor
public protocol SpeechClipOutput: AnyObject {
    func prepare() throws
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable @MainActor () -> Void)
    func play() throws
    func pause()
    func stop()
}

/// 用 AVAudioEngine 把片段排在同一条播放线上，片段之间没有启动延迟。
@MainActor
public final class AudioEngineClipOutput: SpeechClipOutput {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var isAttached = false
    nonisolated(unsafe) private var configurationToken: NSObjectProtocol?
    /// 输出设备变化（插拔耳机等）后引擎会停，需要上层从当前片段重新排队。
    public var onConfigurationChange: (() -> Void)?

    public init() {}

    deinit {
        if let configurationToken { NotificationCenter.default.removeObserver(configurationToken) }
    }

    public func prepare() throws {
        if !isAttached {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: SpeechAudioProcessor.outputFormat)
            isAttached = true
            configurationToken = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.onConfigurationChange?() }
            }
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    public func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable @MainActor () -> Void) {
        node.scheduleBuffer(
            buffer,
            completionCallbackType: .dataPlayedBack,
            completionHandler: Self.playbackCompletionHandler(completion)
        )
    }

    /// AVAudioPlayerNode 在自己的 CompletionHandlerQueue 上回调。在 @MainActor 方法里直接写闭包，
    /// 真机优化包会把闭包推断成 MainActor 隔离，回调时运行时隔离检查直接 trap（EXC_BREAKPOINT）。
    /// 在 nonisolated 静态方法里构造回调，保证它不带 MainActor 隔离，再切回主线程。
    nonisolated private static func playbackCompletionHandler(
        _ completion: @escaping @Sendable @MainActor () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { _ in Task { @MainActor in completion() } }
    }

    public func play() throws {
        try prepare()
        node.play()
    }

    public func pause() {
        node.pause()
    }

    public func stop() {
        node.stop()
    }
}

/// 连续朗读队列：提前并发合成、解码后面的片段，按顺序排进同一个播放器。
@MainActor
public final class GaplessSpeechQueue {
    public typealias Fetch = @Sendable (Int) async throws -> Data

    /// 连续重连超过上限仍未恢复（例如朗读引擎地址失效）。
    public struct NetworkUnavailableError: LocalizedError, Sendable {
        public init() {}
        public var errorDescription: String? { "网络长时间无法连接朗读引擎，已停止朗读，请检查网络或朗读引擎后重试" }
    }

    public var onClipStart: ((Int) -> Void)?
    /// 与 `onClipStart` 同时触发，额外带出该片段的有声时长（不含末尾补的停顿），供边听边看估算句内翻页。
    public var onClipStartWithDuration: ((Int, TimeInterval) -> Void)?
    public var onFinish: (() -> Void)?
    public var onError: ((Error) -> Void)?
    /// 网络异常进入等待重连状态或恢复播放时触发。
    public var onWaitingForNetworkChange: ((Bool) -> Void)?
    public private(set) var currentIndex: Int?
    public private(set) var isPaused = false
    public private(set) var isWaitingForNetwork = false

    private let output: SpeechClipOutput
    private let count: Int
    private let pauses: [TimeInterval]
    private let fetch: Fetch
    private let maxConcurrentFetches: Int
    private let lookahead: Int
    private let retryBaseDelay: TimeInterval
    private let retryMaxDelay: TimeInterval
    private let maxWaitDuration: TimeInterval
    private var waitingSince: Date?
    private let maxScheduled = 2
    private var playGeneration = 0
    private var fetchGeneration = 0
    private var ready: [Int: DecodedClip] = [:]
    private var inFlightTasks: [Int: Task<Void, Never>] = [:]
    private var failedIndices: Set<Int> = []
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0
    nonisolated(unsafe) private var networkMonitor: NetworkRecoveryMonitor?
    private var nextFetch = 0
    private var nextSchedule = 0
    private var scheduled: [(index: Int, voicedDuration: TimeInterval)] = []

    /// - Parameter pauses: 每个片段播完后补的停顿秒数（段内短、换段长）。
    public init(
        count: Int,
        pauses: [TimeInterval],
        output: SpeechClipOutput,
        maxConcurrentFetches: Int = 3,
        lookahead: Int = 6,
        retryBaseDelay: TimeInterval = 1.0,
        retryMaxDelay: TimeInterval = 15.0,
        maxWaitDuration: TimeInterval = 120,
        fetch: @escaping Fetch
    ) {
        self.count = count
        self.pauses = pauses
        self.output = output
        self.maxConcurrentFetches = max(maxConcurrentFetches, 1)
        self.lookahead = max(lookahead, 1)
        self.retryBaseDelay = max(retryBaseDelay, 0)
        self.retryMaxDelay = max(retryMaxDelay, retryBaseDelay)
        self.maxWaitDuration = maxWaitDuration
        self.fetch = fetch
    }

    deinit {
        networkMonitor?.stop()
    }

    /// 片段之间的停顿：同一段落内短一点，换段落长一点。
    public nonisolated static func pauses(paragraphIndices: [Int], withinParagraph: TimeInterval = 0.12, betweenParagraphs: TimeInterval = 0.35) -> [TimeInterval] {
        paragraphIndices.indices.map { index in
            guard index + 1 < paragraphIndices.count else { return betweenParagraphs }
            return paragraphIndices[index + 1] == paragraphIndices[index] ? withinParagraph : betweenParagraphs
        }
    }

    public func start(from index: Int) {
        output.stop()
        playGeneration += 1
        fetchGeneration += 1
        cancelFetchAndRetryState(notifyWaitingReset: true)
        ready = [:]
        scheduled = []
        currentIndex = nil
        isPaused = false
        nextFetch = min(max(index, 0), count)
        nextSchedule = nextFetch
        guard nextSchedule < count else {
            onFinish?()
            return
        }
        do {
            try output.prepare()
            try output.play()
        } catch {
            onError?(error)
            return
        }
        pump()
    }

    public func pause() {
        isPaused = true
        output.pause()
        retryTask?.cancel()
        retryTask = nil
        waitingSince = nil
        stopNetworkMonitor()
        setWaitingForNetwork(false)
    }

    public func resume() {
        isPaused = false
        do {
            try output.play()
        } catch {
            onError?(error)
            return
        }
        if let firstFailed = failedIndices.min() {
            retryAttempt = 0
            nextFetch = min(nextFetch, firstFailed)
        }
        scheduleReady()
        pump()
    }

    public func stop() {
        playGeneration += 1
        fetchGeneration += 1
        cancelFetchAndRetryState(notifyWaitingReset: true)
        output.stop()
        ready = [:]
        scheduled = []
        currentIndex = nil
        isPaused = false
    }

    /// 还没排进播放器的片段重新合成（例如大模型改了说话人、音色变了）。
    public func invalidateUnscheduled() {
        fetchGeneration += 1
        cancelFetchAndRetryState(notifyWaitingReset: true)
        ready = [:]
        nextFetch = nextSchedule
        pump()
    }

    /// 网络恢复时立刻打断退避等待并重试失败片段。
    public func notifyNetworkRecovered() {
        guard !isPaused, retryTask != nil else { return }
        retryTask?.cancel()
        retryTask = nil
        retryAttempt = 0
        if let firstFailed = failedIndices.min() {
            nextFetch = min(nextFetch, firstFailed)
        }
        pump()
    }

    private func cancelInFlightTasks() {
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    private func cancelFetchAndRetryState(notifyWaitingReset: Bool) {
        cancelInFlightTasks()
        retryTask?.cancel()
        retryTask = nil
        failedIndices.removeAll()
        retryAttempt = 0
        waitingSince = nil
        stopNetworkMonitor()
        if notifyWaitingReset {
            setWaitingForNetwork(false)
        } else {
            isWaitingForNetwork = false
        }
    }

    private func clearNetworkRecoveryState() {
        retryTask?.cancel()
        retryTask = nil
        retryAttempt = 0
        waitingSince = nil
        stopNetworkMonitor()
        setWaitingForNetwork(false)
    }

    private func setWaitingForNetwork(_ waiting: Bool) {
        guard isWaitingForNetwork != waiting else { return }
        isWaitingForNetwork = waiting
        onWaitingForNetworkChange?(waiting)
    }

    private func startNetworkMonitorIfNeeded() {
        guard networkMonitor == nil else { return }
        let monitor = NetworkRecoveryMonitor()
        networkMonitor = monitor
        monitor.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.notifyNetworkRecovered()
            }
        }
    }

    private func stopNetworkMonitor() {
        networkMonitor?.stop()
        networkMonitor = nil
    }

    private func pump() {
        guard !isPaused, retryTask == nil else { return }
        while inFlightTasks.count < maxConcurrentFetches, nextFetch < count, nextFetch < nextSchedule + lookahead {
            let index = nextFetch
            nextFetch += 1
            guard index >= nextSchedule, ready[index] == nil, inFlightTasks[index] == nil else { continue }
            let generation = fetchGeneration
            let pause = pauses.indices.contains(index) ? pauses[index] : 0.2
            let fetch = fetch
            let task = Task { [weak self] in
                let result = await Self.load(index: index, pause: pause, fetch: fetch)
                self?.fetchFinished(index: index, generation: generation, result: result)
            }
            inFlightTasks[index] = task
        }
    }

    private nonisolated static func load(index: Int, pause: TimeInterval, fetch: Fetch) async -> Result<DecodedClip, Error> {
        do {
            try Task.checkCancellation()
            let data = try await fetch(index)
            try Task.checkCancellation()
            let buffer = try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let prepared = try SpeechAudioProcessor.prepare(data, trailingPause: pause)
                let totalDuration = Double(prepared.frameLength) / SpeechAudioProcessor.outputFormat.sampleRate
                let voicedDuration = max(totalDuration - max(pause, 0), 0.05)
                return DecodedClip(buffer: prepared, voicedDuration: voicedDuration)
            }.value
            return .success(buffer)
        } catch is CancellationError {
            return .failure(CancellationError())
        } catch {
            return .failure(error)
        }
    }

    private func fetchFinished(index: Int, generation: Int, result: Result<DecodedClip, Error>) {
        guard generation == fetchGeneration else { return }
        inFlightTasks.removeValue(forKey: index)
        switch result {
        case let .success(clip):
            failedIndices.remove(index)
            if failedIndices.isEmpty {
                clearNetworkRecoveryState()
            }
            ready[index] = clip
            scheduleReady()
            pump()
        case let .failure(error):
            if error is CancellationError { return }
            if NetworkErrorClassifier.isNetworkError(error) || NetworkErrorClassifier.isSessionResetCancellation(error) {
                handleNetworkFailure(for: index, generation: generation)
            } else {
                cancelFetchAndRetryState(notifyWaitingReset: false)
                onError?(error)
            }
        }
    }

    private func handleNetworkFailure(for index: Int, generation: Int) {
        failedIndices.insert(index)
        nextFetch = min(nextFetch, index)
        guard !isPaused else { return }
        let since = waitingSince ?? Date()
        waitingSince = since
        if Date().timeIntervalSince(since) >= maxWaitDuration {
            cancelFetchAndRetryState(notifyWaitingReset: false)
            onError?(NetworkUnavailableError())
            return
        }
        setWaitingForNetwork(true)
        startNetworkMonitorIfNeeded()
        guard retryTask == nil else { return }
        let delay = min(retryBaseDelay * pow(2.0, Double(retryAttempt)), retryMaxDelay)
        retryAttempt += 1
        retryTask = Task { [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, generation == self.fetchGeneration, !self.isPaused else { return }
            self.retryTask = nil
            if let firstFailed = self.failedIndices.min() {
                self.nextFetch = min(self.nextFetch, firstFailed)
            }
            self.pump()
        }
    }

    private func scheduleReady() {
        while scheduled.count < maxScheduled, let clip = ready[nextSchedule] {
            ready[nextSchedule] = nil
            let index = nextSchedule
            nextSchedule += 1
            let wasIdle = scheduled.isEmpty
            scheduled.append((index, clip.voicedDuration))
            let generation = playGeneration
            output.schedule(clip.buffer) { [weak self] in
                self?.clipFinished(index: index, generation: generation)
            }
            if wasIdle {
                currentIndex = index
                onClipStart?(index)
                onClipStartWithDuration?(index, clip.voicedDuration)
            }
        }
    }

    private func clipFinished(index: Int, generation: Int) {
        guard generation == playGeneration, scheduled.first?.index == index else { return }
        scheduled.removeFirst()
        if index == count - 1 {
            currentIndex = nil
            onFinish?()
            return
        }
        if let next = scheduled.first {
            currentIndex = next.index
            onClipStart?(next.index)
            onClipStartWithDuration?(next.index, next.voicedDuration)
        }
        scheduleReady()
        pump()
    }
}

struct DecodedClip: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let voicedDuration: TimeInterval
}
