import Foundation
import AVFoundation
import Speech

protocol SpeechStream: AnyObject {
    func append(_ data: Data)
    func finish()
    func cancel()
}

final class DictationStream: SpeechStream {
    let recognizer: SFSpeechRecognizer
    let request = SFSpeechAudioBufferRecognitionRequest()
    var task: SFSpeechRecognitionTask?
    init?(words: [String], text: @escaping (String) -> Void, completed: @escaping (Error?) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR")) else { return nil }
        self.recognizer = recognizer
        request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = true
        request.taskHint = .dictation; request.addsPunctuation = true; request.contextualStrings = words
        task = recognizer.recognitionTask(with: request) { result, error in
            if let result { text(result.bestTranscription.formattedString); if result.isFinal { completed(nil) } }
            else if let error { completed(error) }
        }
    }
    func append(_ data: Data) { if let buffer = pcmBuffer(data) { request.append(buffer) } }
    func finish() { request.endAudio() }
    func cancel() { task?.cancel() }
}

func pcmBuffer(_ data: Data) -> AVAudioPCMBuffer? {
    guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count/2)),
          let channel = buffer.int16ChannelData?[0] else { return nil }
    buffer.frameLength = buffer.frameCapacity
    data.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel, count: data.count))
    return buffer
}

@available(macOS 26.0, *)
final class AnalyzerStream: SpeechStream, @unchecked Sendable {
    let analyzer: SpeechAnalyzer
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    var task: Task<Void, Never>?
    var finisher: Task<Void, Never>?

    static func prepare() async throws -> Bool {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else { return false }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if let installer = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await installer.downloadAndInstall() }
        // Our capture/VAD contract is mono 16 kHz Int16, the Korean module's
        // supported format. Keep the legacy path for an incompatible OS model.
        let formats = await transcriber.availableCompatibleAudioFormats
        return formats.contains { $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16 }
    }
    init(words: [String], text: @escaping @Sendable (String) -> Void, completed: @escaping @Sendable (Error?) -> Void) {
        let transcriber = SpeechTranscriber(locale: Locale(identifier: "ko-KR"), preset: .timeIndexedProgressiveTranscription)
        analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        let (sequence, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        self.continuation = continuation
        let analyzer = analyzer
        task = Task {
            do {
                let context = AnalysisContext(); context.contextualStrings[.general] = words
                try await analyzer.setContext(context)
                async let consume: Void = Self.consume(transcriber, text: text)
                if let end = try await analyzer.analyzeSequence(sequence) { try await analyzer.finalizeAndFinish(through: end) }
                else { await analyzer.cancelAndFinishNow() }
                try await consume
                if !Task.isCancelled { completed(nil) }
            } catch { if !Task.isCancelled { completed(error) } }
        }
    }
    private static func consume(_ transcriber: SpeechTranscriber, text: @escaping @Sendable (String) -> Void) async throws {
        var finals: [Double: String] = [:]
        for try await result in transcriber.results {
            try Task.checkCancellation()
            let value = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if result.isFinal { finals[result.range.start.seconds] = value }
            let confirmed = finals.sorted { $0.key < $1.key }.map(\.value)
            text((confirmed + (result.isFinal ? [] : [value])).joined(separator: " "))
        }
    }
    func append(_ data: Data) {
        guard let buffer = pcmBuffer(data) else { return }
        continuation.yield(AnalyzerInput(buffer: buffer))
    }
    func finish() { continuation.finish() }
    func cancel() {
        continuation.finish(); task?.cancel(); task = nil
        let analyzer = analyzer
        finisher = Task { await analyzer.cancelAndFinishNow() }
    }
}
