import AVFoundation
import Foundation
import Testing
@testable import LegadoCore

@MainActor
private final class FakeClipOutput: SpeechClipOutput {
    var scheduledFrames: [AVAudioFrameCount] = []
    var completions: [@Sendable @MainActor () -> Void] = []
    var isPlaying = false
    var stopCount = 0

    func prepare() throws {}
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable @MainActor () -> Void) {
        scheduledFrames.append(buffer.frameLength)
        completions.append(completion)
    }
    func play() throws { isPlaying = true }
    func pause() { isPlaying = false }
    func stop() {
        stopCount += 1
        completions.removeAll()
    }

    /// 模拟播放器播完最早排进去的片段。
    func finishNext() {
        guard !completions.isEmpty else { return }
        completions.removeFirst()()
    }
}

/// 生成一段 WAV：前后静音，中间 440Hz 正弦波。
private func makeWAV(leadingSilence: Double, tone: Double, trailingSilence: Double, sampleRate: Double = 24_000) -> Data {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    let total = Int((leadingSilence + tone + trailingSilence) * sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
    buffer.frameLength = AVAudioFrameCount(total)
    let lead = Int(leadingSilence * sampleRate), toneFrames = Int(tone * sampleRate)
    for index in 0..<total {
        let inTone = index >= lead && index < lead + toneFrames
        buffer.floatChannelData![0][index] = inTone ? Float(sin(Double(index) * 2 * .pi * 440 / sampleRate)) * 0.5 : 0.0005
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("gapless-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
    catch { return Data() }
    return (try? Data(contentsOf: url)) ?? Data()
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

struct GaplessSpeechQueueTests {
    @Test func trimsSilenceAndAppendsFixedPause() throws {
        let data = makeWAV(leadingSilence: 0.5, tone: 1.0, trailingSilence: 0.8)
        #expect(SpeechAudioProcessor.fileExtension(for: data) == "wav")
        let buffer = try SpeechAudioProcessor.prepare(data, trailingPause: 0.2)
        #expect(buffer.format == SpeechAudioProcessor.outputFormat)
        let seconds = Double(buffer.frameLength) / SpeechAudioProcessor.outputFormat.sampleRate
        // 1 秒有声 + 0.03 前垫 + 0.06 后垫 + 0.2 停顿，误差按 10ms 窗口和重采样放宽。
        #expect(abs(seconds - 1.29) < 0.04)
        let samples = buffer.floatChannelData![0]
        #expect(samples[Int(buffer.frameLength) - 1] == 0)
    }

    @Test func silentAudioBecomesPauseOnly() throws {
        let data = makeWAV(leadingSilence: 0.3, tone: 0, trailingSilence: 0.3)
        let buffer = try SpeechAudioProcessor.prepare(data, trailingPause: 0.1)
        #expect(abs(Double(buffer.frameLength) / 44_100 - 0.1) < 0.001)
    }

    @Test func detectsCommonContainers() {
        #expect(SpeechAudioProcessor.fileExtension(for: Data("ID3\u{3}".utf8)) == "mp3")
        #expect(SpeechAudioProcessor.fileExtension(for: Data([0, 0, 0, 0x20] + Array("ftypM4A ".utf8))) == "m4a")
        #expect(SpeechAudioProcessor.fileExtension(for: Data("OggS".utf8)) == "ogg")
    }

    @Test func pausesAreLongerBetweenParagraphs() {
        let pauses = GaplessSpeechQueue.pauses(paragraphIndices: [0, 0, 1, 2, 2], withinParagraph: 0.1, betweenParagraphs: 0.4)
        #expect(pauses == [0.1, 0.4, 0.4, 0.1, 0.4])
    }

    @Test @MainActor func playsClipsInOrderWithLookahead() async throws {
        let clip = makeWAV(leadingSilence: 0.05, tone: 0.1, trailingSilence: 0.05)
        let output = FakeClipOutput()
        let requested = RequestLog()
        let queue = GaplessSpeechQueue(count: 5, pauses: Array(repeating: 0.1, count: 5), output: output, maxConcurrentFetches: 2, lookahead: 3) { index in
            await requested.begin(index)
            // 让后面的片段先返回，验证仍按顺序播放。
            try await Task.sleep(nanoseconds: UInt64((5 - index) * 3_000_000))
            await requested.end()
            return clip
        }
        var started: [Int] = []
        var durations: [TimeInterval] = []
        var finished = false
        queue.onClipStart = { started.append($0) }
        queue.onClipStartWithDuration = { _, duration in durations.append(duration) }
        queue.onFinish = { finished = true }
        queue.start(from: 0)
        await waitUntil { output.completions.count == 2 }
        #expect(started == [0])
        for _ in 0..<5 {
            await waitUntil { !output.completions.isEmpty }
            output.finishNext()
        }
        #expect(started == [0, 1, 2, 3, 4])
        #expect(durations.count == 5)
        #expect(durations.allSatisfy { $0 > 0.05 })
        #expect(finished)
        #expect(Set(await requested.values) == Set(0..<5))
        #expect(await requested.maxActive <= 2)
    }

    @Test @MainActor func restartFromIndexDropsStaleCallbacks() async throws {
        let clip = makeWAV(leadingSilence: 0, tone: 0.1, trailingSilence: 0)
        let output = FakeClipOutput()
        let queue = GaplessSpeechQueue(count: 4, pauses: [], output: output) { _ in clip }
        var started: [Int] = []
        queue.onClipStart = { started.append($0) }
        queue.start(from: 0)
        await waitUntil { output.completions.count == 2 }
        let stale = output.completions[0]
        queue.start(from: 2)
        await waitUntil { output.completions.count == 2 }
        stale()
        #expect(started == [0, 2])
        #expect(queue.currentIndex == 2)
    }

    @Test @MainActor func reportsFetchFailureAfterRetry() async throws {
        let output = FakeClipOutput()
        let attempts = RequestLog()
        let queue = GaplessSpeechQueue(count: 1, pauses: [], output: output) { index in
            await attempts.append(index)
            throw URLError(.timedOut)
        }
        var failure: Error?
        queue.onError = { failure = $0 }
        queue.start(from: 0)
        await waitUntil { failure != nil }
        #expect(failure is URLError)
        #expect(await attempts.values == [0, 0])
    }
}

private actor RequestLog {
    var values: [Int] = []
    var active = 0
    var maxActive = 0
    func append(_ value: Int) { values.append(value) }
    func begin(_ value: Int) {
        values.append(value)
        active += 1
        maxActive = max(maxActive, active)
    }
    func end() { active -= 1 }
}
