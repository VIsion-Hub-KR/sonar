import AppKit
import AVFoundation
import CoreImage
import CryptoKit
import ScreenCaptureKit
import Vision

struct DisplayChoice: Identifiable, Hashable {
    let id: String
    let displayID: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
    let x: Double
    let y: Double
    let layoutWidth: Double
    let layoutHeight: Double
    let isMain: Bool
    var label: String { "\(name) · \(width) × \(height)" }

    @MainActor static func connected() -> [DisplayChoice] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let displayID = number.uint32Value
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
            let bounds = CGDisplayBounds(displayID)
            return DisplayChoice(id: CFUUIDCreateString(nil, uuid) as String, displayID: displayID,
                                 name: screen.localizedName, width: CGDisplayPixelsWide(displayID), height: CGDisplayPixelsHigh(displayID),
                                 x: bounds.minX, y: bounds.minY, layoutWidth: bounds.width, layoutHeight: bounds.height,
                                 isMain: displayID == CGMainDisplayID())
        }
    }
}

struct MicrophoneChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let builtIn: Bool

    static func connected() -> [MicrophoneChoice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { device in
                let name = device.localizedName
                let builtIn = device.uniqueID == "BuiltInMicrophoneDevice" || name.localizedCaseInsensitiveContains("MacBook")
                    || name.localizedCaseInsensitiveContains("built-in") || name.contains("내장")
                return MicrophoneChoice(id: device.uniqueID, name: name, builtIn: builtIn)
            }.sorted { ($0.builtIn ? 0 : 1, $0.name) < ($1.builtIn ? 0 : 1, $1.name) }
    }
}

// One playable WAV for each uninterrupted capture. Both sources are mixed on
// the serial capture queue before VAD, including silence. Memory is bounded
// by one callback buffer; headers are checkpointed so a crash leaves audio.
final class ContinuousRecording {
    let url: URL
    let metadataURL: URL
    let start: Double
    let sources: [String]
    let microphoneProcessing: String
    let rate = 16_000
    private var file: FileHandle?
    private var frames = 0
    private var cursors: [String: Int] = [:]
    private var checkpoint = 0
    init(directory: URL, start: Double, sources: [String], microphoneProcessing: String = "none") throws {
        self.start = start; self.sources = sources; self.microphoneProcessing = microphoneProcessing
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "녹음_" + timeLabel(start).replacingOccurrences(of: ":", with: "-") + "_" + String(UUID().uuidString.prefix(8))
        url = directory.appendingPathComponent(name+".wav")
        metadataURL = directory.appendingPathComponent(name+".json")
        try Data(repeating: 0, count: 44).write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forUpdating: url)
        try writeHeader(); try writeMetadata(complete: false)
    }
    deinit { try? file?.close() }
    func append(source: String, samples: [Float], at time: Double) throws {
        guard let file, sources.contains(source), !samples.isEmpty else { return }
        let measured = max(0, Int(((time-start)*Double(rate)).rounded()))
        var position = cursors[source] ?? measured
        // Keep the sample clock stable through callback jitter, but preserve
        // actual device/silence gaps rather than concatenating over them.
        if abs(measured-position) > rate/4 { position = measured }
        let end = position+samples.count
        guard end < Int(UInt32.max/2)-22 else { throw NSError(domain: "LectureRecording", code: 1, userInfo: [NSLocalizedDescriptionKey:"녹음 파일의 최대 길이에 도달했습니다. 일시정지 후 재개해 주세요."]) }
        try pad(to: end)
        try file.seek(toOffset: UInt64(44+position*2))
        var bytes = try file.read(upToCount: samples.count*2) ?? Data()
        if bytes.count < samples.count*2 { bytes.append(Data(repeating: 0, count: samples.count*2-bytes.count)) }
        for index in samples.indices {
            let old = Int32(Int16(bitPattern: UInt16(bytes[index*2]) | UInt16(bytes[index*2+1]) << 8))
            let value = samples[index].isFinite ? max(-1, min(1, samples[index])) : 0
            let mixed = Int16(clamping: old + Int32(value*32767))
            let bits = UInt16(bitPattern: mixed)
            bytes[index*2] = UInt8(truncatingIfNeeded: bits); bytes[index*2+1] = UInt8(truncatingIfNeeded: bits >> 8)
        }
        try file.seek(toOffset: UInt64(44+position*2)); try file.write(contentsOf: bytes)
        cursors[source] = end
        if frames-checkpoint >= rate { try writeHeader(); checkpoint = frames }
    }
    private func pad(to end: Int) throws {
        guard let file, end > frames else { return }
        try file.seekToEnd()
        var remaining = (end-frames)*2
        let zero = Data(repeating: 0, count: 32_000)
        while remaining > 0 { let n = min(remaining, zero.count); try file.write(contentsOf: zero.prefix(n)); remaining -= n }
        frames = end
    }
    private func writeHeader() throws {
        guard let file else { return }
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) { var little = value.littleEndian; withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) } }
        bytes.append(contentsOf: "RIFF".utf8); append(UInt32(frames*2+36)); bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(rate)); append(UInt32(rate*2)); append(UInt16(2)); append(UInt16(16))
        bytes.append(contentsOf: "data".utf8); append(UInt32(frames*2))
        try file.seek(toOffset: 0); try file.write(contentsOf: bytes)
    }
    private func writeMetadata(complete: Bool) throws {
        let data: [String: Any] = ["file":url.lastPathComponent, "start":start, "end":start+Double(frames)/Double(rate),
                                   "sources":sources, "microphone_processing":microphoneProcessing, "sample_rate":rate, "format":"PCM16 mono mix", "complete":complete]
        try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted,.sortedKeys]).write(to: metadataURL, options: .atomic)
    }
    func finish(at time: Double) throws {
        guard let file else { return }
        defer { try? file.close(); self.file = nil }
        try pad(to: max(0, Int(((time-start)*Double(rate)).rounded())))
        try writeHeader(); try file.synchronize(); try writeMetadata(complete: true)
    }
}

// Each source has its own format converter, sample clock, overlap and chunk files.
// Interleaving microphone/system callbacks into one buffer would corrupt timing and speech.
final class AudioChannel {
    let source: String
    let directory: URL
    let rate = 16_000
    var samples: [Float] = []
    var totalFrames = 0
    var sequence = 0
    var archiveScanned = false
    var offset: Double?
    private var archiveSamples: [Float] = []
    private var archiveStart: Double?
    // Speech still receives each packet immediately. Only disk mixing is
    // batched: ten 10ms packets become one bounded 100ms archive write.
    func archive(_ values: [Float], at start: Double) throws {
        if let first = archiveStart, abs(start-(first+Double(archiveSamples.count)/Double(rate))) > 0.25 {
            try flushArchive()
        }
        if archiveStart == nil { archiveStart = start }
        archiveSamples.append(contentsOf: values)
        if archiveSamples.count >= rate/10 { try flushArchive() }
    }
    func flushArchive() throws {
        guard let start = archiveStart, !archiveSamples.isEmpty else { return }
        try onArchive?(archiveSamples, start)
        archiveSamples.removeAll(keepingCapacity: true); archiveStart = nil
    }
    var converter: AVAudioConverter?
    var inputFormat: AVAudioFormat?
    var receivedFrames = 0
    var emittedChunks = 0
    var retainedOverlapFrames = 0
    var level = 0.0
    var muted = false
    var onConverted: (([Float], Double) throws -> Void)?
    var onSamples: (([Float], Double) -> Void)?
    var onRawSamples: (([Float], Double) -> Void)?
    var onArchive: (([Float], Double) throws -> Void)?

    init(source: String, directory: URL) {
        self.source = source; self.directory = directory
    }
    func scanArchiveIfNeeded() {
        guard !archiveScanned else { return }
        archiveScanned = true
        // A new capture object is created on every resume. Continue the archive
        // sequence even if only a WAV or its metadata survived an interrupted write.
        let prefix = "chunk_" + source + "_"
        sequence = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "json"].contains($0.pathExtension) }
            .compactMap { file -> Int? in
                let name = file.deletingPathExtension().lastPathComponent
                return name.hasPrefix(prefix) ? Int(name.dropFirst(prefix.count)) : nil
            }.max() ?? 0
    }

    func consume(_ buffer: CMSampleBuffer, elapsed: Double, presentationStart: Double? = nil) throws {
        guard buffer.isValid, let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd) else { return }
        let count = CMSampleBufferGetNumSamples(buffer)
        guard count > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        pcm.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(count), into: pcm.mutableAudioBufferList) == noErr,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false) else { return }
        if inputFormat != format {
            inputFormat = format
            converter = AVAudioConverter(from: format, to: target)
        }
        let capacity = AVAudioFrameCount(ceil(Double(count) * Double(rate) / format.sampleRate) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity), let converter else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData
            return pcm
        }
        if let error { throw error }
        guard output.frameLength > 0, let data = output.floatChannelData?[0] else { return }
        let rawValues = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
        let values = muted ? [Float](repeating: 0, count: rawValues.count) : rawValues
        // Re-anchor after a device/silence gap; do not collapse minutes of silence out of the timeline.
        let start = max(0, presentationStart ?? (elapsed - Double(values.count) / Double(rate)))
        onRawSamples?(rawValues, start)
        if let onConverted { try onConverted(values, start) }
        else { try acceptPCM(values, at: start) }
    }

    func acceptPCM(_ input: [Float], at measured: Double) throws {
        // Gate both sides of AEC: the filter must never reintroduce a muted
        // microphone into transcription, levels, chunks or the saved mix.
        let values = muted ? [Float](repeating: 0, count: input.count) : input
        guard !values.isEmpty else { return }
        let expected = (offset ?? measured) + Double(totalFrames) / Double(rate)
        if offset != nil && abs(measured - expected) > 0.05 {
            try flush(); samples.removeAll(); totalFrames = 0; offset = measured
        }
        if offset == nil { offset = measured }
        let start = (offset ?? measured) + Double(totalFrames) / Double(rate)
        level = min(1, sqrt(values.reduce(0.0) { $0 + Double($1 * $1) } / Double(values.count)) * 8)
        onSamples?(values, start)
        try archive(values, at: start)
        samples.append(contentsOf: values); totalFrames += values.count; receivedFrames += values.count
        if samples.count >= rate * 18 {
            try emitChunk()
            samples = Array(samples.suffix(rate * 3))
            retainedOverlapFrames = samples.count
        }
    }

    func flush() throws {
        try flushArchive()
        // An overlap alone is already in the last emitted chunk.
        if !samples.isEmpty && samples.count > retainedOverlapFrames { try emitChunk() }
        samples.removeAll()
        retainedOverlapFrames = 0
    }

    func emitChunk() throws {
        guard !samples.isEmpty else { return }
        let rms = sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
        guard rms > 0.0008 else { return }
        // The scan belongs on the capture queue at first write. Merely opening
        // a sidebar record must not enumerate hundreds of cloud audio files.
        scanArchiveIfNeeded()
        var wav: URL
        repeat {
            sequence += 1
            wav = directory.appendingPathComponent(String(format: "chunk_%@_%06d.wav", source, sequence))
        } while FileManager.default.fileExists(atPath: wav.path)
            || FileManager.default.fileExists(atPath: wav.deletingPathExtension().appendingPathExtension("json").path)
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        let payload = UInt32(samples.count * 2)
        bytes.append(contentsOf: Array("RIFF".utf8)); append(payload + 36)
        bytes.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        bytes.append(contentsOf: Array("data".utf8)); append(payload)
        for value in samples { append(Int16(max(-1, min(1, value.isFinite ? value : 0)) * 32767)) }
        try bytes.write(to: wav, options: .withoutOverwriting)
        let end = (offset ?? 0) + Double(totalFrames) / Double(rate)
        let start = end - Double(samples.count) / Double(rate)
        let metadata: [String: Any] = ["source": source, "start": start, "end": end, "rms": rms,
                                      "wall_start": Date().timeIntervalSince1970 - Double(samples.count) / Double(rate),
                                      "wall_end": Date().timeIntervalSince1970]
        try JSONSerialization.data(withJSONObject: metadata).write(to: wav.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
        emittedChunks += 1
    }
}

final class DirectCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let run: URL
    let queue = DispatchQueue(label: "lecture.capture", qos: .userInitiated)
    let screenQueue = DispatchQueue(label: "lecture.screenEncode", qos: .utility)
    var frameBusy = false
    lazy var imageContext = CIContext(options: [.cacheIntermediates: false])
    var origin = ProcessInfo.processInfo.systemUptime
    var stream: SCStream?
    var microphone: AudioChannel
    var system: AudioChannel
    var onLevel: ((String, Double) -> Void)?
    var onFrame: ((ScreenFrame) -> Void)?
    var onScreenEvent: ((ScreenEvent) -> Void)?
    var onScreenFailure: ((String) -> Void)?
    var spanStart = 0.0
    var onFailure: ((String) -> Void)?
    var onPCM: ((String, [Float], Double) -> Void)?
    var recording: ContinuousRecording?
    var echo: AcousticEchoCanceller?
    var echoTimer: DispatchSourceTimer?
    var lastFrameAt = -Double.infinity
    var lastLevelAt: [String: Double] = [:]
    var lastDigest = ""
    var frameCount = 0
    var accepting = false
    var displayName = ""
    var microphoneID = ""
    var systemEnabled = false
    var screenEnabled = true
    var generation = UUID().uuidString
    var useNativeOCR = false
    let ocrQueue = DispatchQueue(label: "lecture.screenText", qos: .utility)
    var ocrRunning = false
    var lastOCR = -Double.infinity

    init(run: URL) {
        self.run = run
        microphone = AudioChannel(source: "microphone", directory: run.appendingPathComponent("audio"))
        system = AudioChannel(source: "system", directory: run.appendingPathComponent("audio"))
        super.init()
        microphone.onSamples = { [weak self] values, time in self?.onPCM?("microphone", values, time) }
        // Keep the echo reference separate from the muted recording channel.
        system.onRawSamples = { [weak self] values, time in self?.echo?.addReference(values, at: time) }
        system.onSamples = { [weak self] values, time in self?.onPCM?("system", values, time) }
        microphone.onArchive = { [weak self] values, time in try self?.recording?.append(source: "microphone", samples: values, at: time) }
        system.onArchive = { [weak self] values, time in try self?.recording?.append(source: "system", samples: values, at: time) }
    }

    @MainActor func start(display: DisplayChoice, microphoneID: String?, systemAudio: Bool, timeOffset: Double = 0, echoCancellation: Bool = true, microphoneMuted: Bool = false, screenCapture: Bool = true) async throws {
        guard #available(macOS 15.0, *) else {
            throw NSError(domain: "Lecture", code: 15, userInfo: [NSLocalizedDescriptionKey: "마이크와 컴퓨터 소리 동시 입력에는 macOS 15 이상이 필요합니다."])
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let selected = content.displays.first(where: { $0.displayID == display.displayID }) else {
            throw NSError(domain: "Lecture", code: 2, userInfo: [NSLocalizedDescriptionKey: "선택한 모니터 연결이 해제됐습니다. 설정에서 다시 선택해 주세요."])
        }
        let config = SCStreamConfiguration()
        let scale = min(1, 2560.0 / Double(display.width))
        config.width = max(2, Int(Double(display.width) * scale) / 2 * 2)
        config.height = max(2, Int(Double(display.height) * scale) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 5, timescale: 1)
        config.queueDepth = 3; config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = true; config.excludesCurrentProcessAudio = true
        config.sampleRate = 16_000; config.channelCount = 1
        config.captureMicrophone = microphoneID != nil
        config.microphoneCaptureDeviceID = microphoneID
        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: selected, excludingApplications: ownApp, exceptingWindows: [])
        let active = SCStream(filter: filter, configuration: config, delegate: self)
        if screenCapture { try active.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) }
        try active.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if microphoneID != nil { try active.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        self.displayName = display.name; self.microphoneID = microphoneID ?? ""; self.systemEnabled = systemAudio; self.screenEnabled = screenCapture
        stream = active
        await withCheckedContinuation { continuation in
            screenQueue.async { self.lastFrameAt = -Double.infinity; self.lastDigest = ""; self.lastOCR = -Double.infinity; continuation.resume() }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.microphone.muted = microphoneMuted; self.system.muted = !systemAudio
                    if echoCancellation && microphoneID != nil {
                        let echo = try AcousticEchoCanceller()
                        echo.onOutput = { [weak self] values, time in try self?.microphone.acceptPCM(values, at: time) }
                        self.echo = echo
                        self.microphone.onConverted = { [weak self] values, time in
                            guard let self else { return }
                            try self.echo?.addMicrophone(values, at: time, now: ProcessInfo.processInfo.systemUptime-self.origin)
                        }
                        let timer = DispatchSource.makeTimerSource(queue: self.queue)
                        timer.schedule(deadline: .now()+0.02, repeating: 0.02, leeway: .milliseconds(5))
                        timer.setEventHandler { [weak self] in
                            guard let self, self.accepting else { return }
                            do { try self.echo?.drain(before: ProcessInfo.processInfo.systemUptime-self.origin-0.12) }
                            catch { self.onFailure?(error.localizedDescription) }
                        }
                        self.echoTimer = timer; timer.resume()
                    }
                    self.recording = try ContinuousRecording(directory: self.run.appendingPathComponent("recordings"), start: timeOffset,
                        sources: [microphoneID != nil ? "microphone" : nil, "system"].compactMap { $0 },
                        microphoneProcessing: self.echo == nil ? "none" : "speexdsp-1.2.1-aec")
                    self.origin = ProcessInfo.processInfo.systemUptime-timeOffset
                    self.spanStart = timeOffset; self.generation = UUID().uuidString
                    if self.screenEnabled { self.publishScreenEvent(ScreenEvent(span: ScreenSpan(generation: self.generation, start: timeOffset))) }
                    self.accepting = true; self.writeInputState(); self.writeDiagnostics(active: true); continuation.resume()
                } catch {
                    self.echoTimer?.cancel(); self.echoTimer = nil; self.echo = nil; self.microphone.onConverted = nil
                    continuation.resume(throwing: error)
                }
            }
        }
        do { try await active.startCapture() }
        catch { await stop(); throw error }
    }

    // Both switches preserve the speech generation and continuous recording.
    func setSystemAudioEnabled(_ enabled: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async {
                do { try self.system.flush() }
                catch { self.onFailure?(error.localizedDescription) }
                self.systemEnabled = enabled; self.system.muted = !enabled
                if !enabled { self.system.level = 0; self.onLevel?("system", 0) }
                self.writeInputState(); self.writeDiagnostics(active: self.accepting)
                continuation.resume()
            }
        }
    }

    @MainActor func setScreenCaptureEnabled(_ enabled: Bool) async throws {
        let changed = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.screenEnabled != enabled) }
        }
        guard changed else { return }
        if let active = stream {
            if enabled { try active.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) }
            else { try active.removeStreamOutput(self, type: .screen) }
        }
        await withCheckedContinuation { continuation in
            queue.async {
                self.closeScreenSpan()
                self.screenEnabled = enabled; self.generation = UUID().uuidString
                self.spanStart = max(0, ProcessInfo.processInfo.systemUptime-self.origin)
                if self.accepting && enabled {
                    self.publishScreenEvent(ScreenEvent(span: ScreenSpan(generation: self.generation, start: self.spanStart)))
                }
                self.writeInputState(); self.writeDiagnostics(active: self.accepting)
                continuation.resume()
            }
        }
        await withCheckedContinuation { continuation in
            screenQueue.async {
                self.lastFrameAt = -Double.infinity; self.lastDigest = ""; self.lastOCR = -Double.infinity
                continuation.resume()
            }
        }
    }

    func writeInputState() {
        guard accepting else { return }
        let event: [String: Any] = ["elapsed": max(0, ProcessInfo.processInfo.systemUptime-origin),
            "screen_capture_enabled": screenEnabled, "system_audio": systemEnabled, "microphone_muted": microphone.muted]
        let url = run.appendingPathComponent("capture-input-journal.jsonl")
        do {
            if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: Data()) }
            let file = try FileHandle(forWritingTo: url); defer { try? file.close() }
            try file.seekToEnd(); var data = try JSONSerialization.data(withJSONObject: event); data.append(10)
            try file.write(contentsOf: data)
        } catch { onScreenFailure?("입력 상태 저장 실패: " + error.localizedDescription) }
    }

    func setMicrophoneMuted(_ muted: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async {
                // Drain only already captured audio before the transition.
                // Unmute also drains pending AEC while the old mute gate holds.
                do { try self.echo?.flush(); try self.microphone.flush() }
                catch { self.onFailure?(error.localizedDescription) }
                self.microphone.muted = muted
                if muted { self.microphone.level = 0; self.onLevel?("microphone", 0) }
                self.writeInputState(); self.writeDiagnostics(active: self.accepting)
                continuation.resume()
            }
        }
    }

    func stop() async {
        let active = stream; stream = nil
        try? await active?.stopCapture()
        await withCheckedContinuation { continuation in
            queue.async {
                self.closeScreenSpan()
                self.accepting = false
                self.echoTimer?.cancel(); self.echoTimer = nil
                do { try self.echo?.flush(); try self.microphone.flush(); try self.system.flush() }
                catch { self.onFailure?(error.localizedDescription) }
                do { try self.recording?.finish(at: ProcessInfo.processInfo.systemUptime-self.origin) }
                catch { self.onFailure?(error.localizedDescription) }
                self.recording = nil
                self.writeDiagnostics(active: false)
                self.microphone.onConverted = nil; self.echo = nil
                continuation.resume()
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            self.closeScreenSpan()
            self.accepting = false
            self.echoTimer?.cancel(); self.echoTimer = nil
            try? self.echo?.flush(); try? self.microphone.flush(); try? self.system.flush()
            try? self.recording?.finish(at: ProcessInfo.processInfo.systemUptime-self.origin); self.recording = nil
            self.writeDiagnostics(active: false)
            self.microphone.onConverted = nil; self.echo = nil
            self.onFailure?(error.localizedDescription)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, buffer.isValid else { return }
        do {
            if type == .screen {
                guard screenEnabled, !frameBusy else { return }
                frameBusy = true
                let token = generation
                let capturedAt = ProcessInfo.processInfo.systemUptime-origin
                screenQueue.async {
                    defer { self.queue.async { self.frameBusy = false } }
                    do { try self.saveFrame(buffer, generation: token, capturedAt: capturedAt) }
                    catch { self.onScreenFailure?(error.localizedDescription) }
                }
                return
            }
            let channel: AudioChannel
            if type == .audio { channel = system }
            else if #available(macOS 15.0, *), type == .microphone { channel = microphone }
            else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime-origin
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let clock = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            let measured = pts-clock+elapsed
            let presentation = measured.isFinite && abs(measured-elapsed) < 2 ? max(0, measured) : nil
            try channel.consume(buffer, elapsed: elapsed, presentationStart: presentation)
            let now = ProcessInfo.processInfo.systemUptime
            if now - (lastLevelAt[channel.source] ?? -.infinity) >= 0.25 {
                lastLevelAt[channel.source] = now
                onLevel?(channel.source, channel.level)
            }
        } catch { onFailure?(error.localizedDescription) }
    }

    func saveFrame(_ buffer: CMSampleBuffer, generation token: String, capturedAt: Double) throws {
        guard queue.sync(execute: { self.accepting && self.screenEnabled && self.generation == token }) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // The stream itself runs at 0.2fps. Allow scheduling jitter around
        // five seconds rather than accidentally rejecting every other frame.
        guard now - lastFrameAt >= 4.9, let pixel = CMSampleBufferGetImageBuffer(buffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        lastFrameAt = now
        defer { queue.async { self.writeDiagnostics(active: self.accepting) } }
        guard let cgImage = imageContext.createCGImage(CIImage(cvPixelBuffer: pixel), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))),
              let jpeg = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) else { return }
        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        guard digest != lastDigest else { return }
        guard queue.sync(execute: { self.accepting && self.screenEnabled && self.generation == token }) else { return }
        let frames = run.appendingPathComponent("frames")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        let stamp = Date().timeIntervalSince1970
        let frameID = UUID().uuidString
        let path = frames.appendingPathComponent("frame_\(Int(stamp * 1000))_\(frameID.prefix(6)).jpg")
        try jpeg.write(to: path, options: .atomic)
        let frame = ScreenFrame(id: frameID, elapsed: capturedAt, wallTime: stamp, image: "frames/"+path.lastPathComponent,
                                sha256: digest, generation: token, display: displayName)
        let committed = queue.sync { () -> Bool in
            guard self.accepting && self.screenEnabled && self.generation == token else { return false }
            return self.publishScreenEvent(ScreenEvent(frame: frame))
        }
        guard committed else { try? FileManager.default.removeItem(at: path); return }
        let meta: [String: Any] = ["image_path": path.path, "at": stamp, "scene": displayName,
                                   "sha256": digest, "source": "display", "display": displayName,
                                   "capture_generation": token, "elapsed": capturedAt, "frame_id": frameID]
        try JSONSerialization.data(withJSONObject: meta).write(to: run.appendingPathComponent("latest-frame.json"), options: .atomic)
        lastDigest = digest; queue.async { self.frameCount += 1 }
        onFrame?(frame)
        if useNativeOCR && !ocrRunning && now - lastOCR >= 30 {
            lastOCR = now; ocrRunning = true
            let currentGeneration = token
            ocrQueue.async {
                defer { self.queue.async { self.ocrRunning = false } }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["ko-KR", "en-US"]
                request.usesLanguageCorrection = false
                request.usesCPUOnly = true
                do {
                    try VNImageRequestHandler(cgImage: cgImage).perform([request])
                    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.filter { $0.count > 2 }
                    var observation = meta
                    observation["screen_summary"] = "선택한 화면의 문자 관찰"
                    observation["screen_facts"] = Array(lines.prefix(20))
                    observation["uncertainties"] = ["문자 중심 분석 · 도표의 관계는 해석하지 않습니다"]
                    observation["analysis_seconds"] = ProcessInfo.processInfo.systemUptime - now
                    observation["mode"] = "native-ocr-cpu"
                    self.queue.async {
                        guard self.generation == currentGeneration && self.accepting && self.screenEnabled else { return }
                        try? JSONSerialization.data(withJSONObject: observation).write(to: self.run.appendingPathComponent("visual.json"), options: .atomic)
                    }
                } catch {
                    // OCR failure must not interrupt audio capture or invent a screen description.
                    let message = error.localizedDescription
                    self.queue.async {
                        guard self.generation == currentGeneration && self.accepting && self.screenEnabled else { return }
                        try? message.write(to: self.run.appendingPathComponent("ocr-error.txt"), atomically: true, encoding: .utf8)
                    }
                }
            }
        }
    }

    @discardableResult func publishScreenEvent(_ event: ScreenEvent) -> Bool {
        do { try ScreenJournal.append(event, in: run); onScreenEvent?(event); return true }
        catch { onScreenFailure?("화면 근거 저장 실패: "+error.localizedDescription); return false }
    }
    func closeScreenSpan() {
        guard accepting, screenEnabled else { return }
        publishScreenEvent(ScreenEvent(span: ScreenSpan(generation: generation, start: spanStart,
            end: max(spanStart, ProcessInfo.processInfo.systemUptime-origin))))
    }

    func writeDiagnostics(active: Bool) {
        let value: [String: Any] = ["active": active, "source": "ScreenCaptureKit", "display": displayName,
            "microphone_id": microphoneID, "microphone_muted": microphone.muted, "system_audio": systemEnabled, "screen_capture_enabled": screenEnabled, "frames": frameCount,
            "echo_cancellation": echo == nil ? "off" : "speexdsp-1.2.1", "echo_frames": echo?.frames ?? 0,
            "echo_reference_misses": echo?.referenceMisses ?? 0, "echo_resets": echo?.resets ?? 0,
            "microphone_frames": microphone.receivedFrames, "system_frames": system.receivedFrames,
            "microphone_chunks": microphone.emittedChunks, "system_chunks": system.emittedChunks,
            "at": Date().timeIntervalSince1970]
        try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted).write(to: run.appendingPathComponent("capture-state.json"), options: .atomic)
    }
}
