import Foundation
@preconcurrency import AVFoundation
import Speech
import Combine

struct AudioImportMetadata: Codable, Equatable {
    var filename: String
    var originalPath: String
    var state: String
    var error: String? = nil
    var duration: Double? = nil
    // Source file creation date; titles use it as the recording date.
    var recordedAt: Double? = nil
}

@MainActor final class AudioImportProgress: ObservableObject {
    @Published var fraction = 0.0
    @Published var message = ""
}

struct AudioImportResult: Sendable { let duration: Double; let paragraphs: Int }

// File decoding and ASR run on one utility task. Unlike live capture's bounded
// FIFO, file analysis consumes the complete recording without dropping audio.
enum AudioFileImport {
    // Recording date written in the file name: 260610_, 2026-12-01, "11-06 " (year from today).
    static func filenameDate(_ name: String, now: Date = Date()) -> Date? {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        func match(_ pattern: String) -> [Int]? {
            guard let found = try? NSRegularExpression(pattern: pattern).firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
            return (1..<found.numberOfRanges).compactMap { Range(found.range(at: $0), in: name).flatMap { Int(name[$0]) } }
        }
        var parts: [Int]?
        if let v = match(#"^(\d{2})(\d{2})(\d{2})_"#) { parts = [2000+v[0], v[1], v[2]] }
        else if let v = match(#"^(20\d{2})-(\d{2})-(\d{2})"#) { parts = v }
        else if let v = match(#"^(\d{2})-(\d{2})\s"#) {
            let today = calendar.dateComponents([.year, .month], from: now)
            parts = [today.year! - (v[0] > today.month! ? 1 : 0), v[0], v[1]]
        }
        guard let p = parts, (1...12).contains(p[1]), (1...31).contains(p[2]) else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12))
    }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "AudioFileImport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    static func process(source: URL, run: URL, words: [String],
                        progress: @escaping @Sendable (Double, String) async -> Void,
                        commit: @escaping @Sendable ([Paragraph]) async -> Void) async throws -> AudioImportResult {
        guard #available(macOS 26.0, *) else { throw failure("음성 파일 전사는 macOS 26 이상에서 지원합니다.") }
        try Task.checkCancellation()
        let originals = run.appendingPathComponent("imports", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let original = originals.appendingPathComponent(source.lastPathComponent)
        await progress(0, "원본을 보관하고 있습니다")
        try FileManager.default.copyItem(at: source, to: original)
        try Task.checkCancellation()
        let directory = run.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let wav = directory.appendingPathComponent("가져온_음성.wav")
        let duration = try await normalize(source: original, destination: wav, progress: progress)
        let metadata: [String: Any] = ["file": wav.lastPathComponent, "start": 0.0, "end": duration,
            "sources": ["imported"], "sample_rate": 16000, "format": "PCM16 mono", "complete": true]
        try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            .write(to: wav.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
        try Task.checkCancellation()
        await progress(0.25, "기기 내 음성 전사를 준비하고 있습니다")
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw failure("이 Mac에서 한국어 파일 전사를 사용할 수 없습니다. 원본과 재생용 음성은 보관했습니다.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedTranscriptionWithAlternatives)
        if let installer = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            await progress(0.25, "한국어 전사 모델을 준비하고 있습니다")
            try await installer.downloadAndInstall()
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))
        return try await withTaskCancellationHandler {
            do {
                let context = AnalysisContext(); context.contextualStrings[.general] = words
                try await analyzer.setContext(context)
                let audio = try AVAudioFile(forReading: wav)
                async let count = consume(transcriber, duration: duration, run: run, progress: progress, commit: commit)
                if let end = try await analyzer.analyzeSequence(from: audio) {
                    try Task.checkCancellation()
                    try await analyzer.finalizeAndFinish(through: end)
                } else { await analyzer.cancelAndFinishNow() }
                let paragraphs = try await count
                try Task.checkCancellation()
                return AudioImportResult(duration: duration, paragraphs: paragraphs)
            } catch { await analyzer.cancelAndFinishNow(); throw error }
        } onCancel: { Task { await analyzer.cancelAndFinishNow() } }
    }

    @available(macOS 26.0, *)
    private static func consume(_ transcriber: SpeechTranscriber, duration: Double, run: URL,
                                progress: @escaping @Sendable (Double, String) async -> Void,
                                commit: @escaping @Sendable ([Paragraph]) async -> Void) async throws -> Int {
        var pending: [Paragraph] = [], seen = Set<String>()
        var lastUpdate = -Double.infinity
        do {
        for try await result in transcriber.results {
            try Task.checkCancellation()
            guard result.isFinal else { continue }
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            let start = result.range.start.seconds, end = CMTimeRangeGetEnd(result.range).seconds
            guard !text.isEmpty, start.isFinite, end.isFinite else { continue }
            let id = "import-\(Int((max(0, start)*1000).rounded()))-\(Int((end*1000).rounded()))"
            guard seen.insert(id).inserted else { continue }
            let row = Paragraph(id: id, start: max(0, start), end: min(duration, max(start, end)), text: text)
            try LectureStore.appendJournal(row, to: run.appendingPathComponent("transcript-journal.jsonl"))
            pending.append(row)
            let now = ProcessInfo.processInfo.systemUptime
            if now-lastUpdate >= 0.5 || pending.count >= 20 {
                await commit(pending); pending.removeAll(keepingCapacity: true); lastUpdate = now
                await progress(0.25+0.74*min(1, end/max(0.01, duration)), "음성 전사 중 · \(timeLabel(end)) / \(timeLabel(duration))")
            }
        }
        } catch {
            // An interrupted result stream must still publish every paragraph
            // already committed to the durable journal before saving the record.
            if !pending.isEmpty { await commit(pending) }
            throw error
        }
        if !pending.isEmpty { await commit(pending) }
        return seen.count
    }

    // Fixed-size PCM buffers keep memory independent of recording length. Write
    // the same 44-byte WAV contract used by the existing playback scanner.
    static func normalize(source: URL, destination: URL,
                          progress: @escaping @Sendable (Double, String) async -> Void) async throws -> Double {
        let input: AVAudioFile
        do { input = try AVAudioFile(forReading: source) }
        catch { throw failure("읽을 수 없는 음성 파일입니다. WAV, M4A, MP3, AIFF 파일을 선택해 주세요. (\(error.localizedDescription))") }
        guard input.length > 0, input.processingFormat.sampleRate > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input.processingFormat, to: target),
              let incoming = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 32768),
              let outgoing = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else {
            throw failure("비어 있거나 변환할 수 없는 음성 파일입니다.")
        }
        let temporary = destination.appendingPathExtension("part")
        try Data(repeating: 0, count: 44).write(to: temporary, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: temporary)
        defer { try? file.close() }
        try file.seek(toOffset: 44)
        var frames = 0, lastUpdate = -Double.infinity
        while true {
            try Task.checkCancellation()
            var convertError: NSError?, readError: Error?
            let status = converter.convert(to: outgoing, error: &convertError) { requested, state in
                if Task.isCancelled { state.pointee = .endOfStream; return nil }
                if input.framePosition >= input.length { state.pointee = .endOfStream; return nil }
                do {
                    try input.read(into: incoming, frameCount: min(requested, incoming.frameCapacity))
                    state.pointee = incoming.frameLength == 0 ? .endOfStream : .haveData
                    return incoming.frameLength == 0 ? nil : incoming
                } catch { readError = error; state.pointee = .endOfStream; return nil }
            }
            if let readError { throw readError }; if let convertError { throw convertError }
            try Task.checkCancellation()
            if outgoing.frameLength > 0, let samples = outgoing.int16ChannelData?[0] {
                frames += Int(outgoing.frameLength)
                guard frames < Int((UInt32.max-36)/2) else { throw failure("음성 파일이 너무 깁니다. 나누어 가져와 주세요.") }
                try file.write(contentsOf: Data(bytes: samples, count: Int(outgoing.frameLength)*2))
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now-lastUpdate >= 0.25 {
                lastUpdate = now
                await progress(0.24*Double(input.framePosition)/Double(input.length), "재생용 음성을 준비하고 있습니다")
            }
            if status == .endOfStream { break }
            if status == .error { throw failure("음성 파일 변환에 실패했습니다.") }
        }
        guard frames > 0 else { throw failure("음성 파일에 재생할 소리가 없습니다.") }
        var header = Data()
        func put<T: FixedWidthInteger>(_ value: T) { var little = value.littleEndian; withUnsafeBytes(of: &little) { header.append(contentsOf: $0) } }
        header.append(contentsOf: "RIFF".utf8); put(UInt32(frames*2+36)); header.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(16000)); put(UInt32(32000)); put(UInt16(2)); put(UInt16(16))
        header.append(contentsOf: "data".utf8); put(UInt32(frames*2))
        try file.seek(toOffset: 0); try file.write(contentsOf: header); try file.synchronize(); try file.close()
        try FileManager.default.moveItem(at: temporary, to: destination)
        return Double(frames)/16000
    }
}
