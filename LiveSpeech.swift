import Foundation
import AVFoundation
import Speech

// The capture callback only enqueues PCM. Mixing, VAD I/O and recognition run
// off the UI/capture queues. Native on-device ASR never uploads audio.
final class LiveSpeech: @unchecked Sendable {
    struct Recognition {
        let stream: SpeechStream
        let start: Double
        var end: Double = 0
        var text = ""
        var valid = false
        var ended = false
        var finalized = false
    }
    let project: URL
    let runtime: URL?
    let queue = DispatchQueue(label: "lecture.liveSpeech", qos: .userInitiated)
    var process: Process?
    var input: FileHandle?
    var reader: FileHandle?
    var errorReader: FileHandle?
    var startupPhase = "Python 시작"
    var startupAt = 0.0
    var startupDiagnostic: URL?
    var standardError = Data()
    var outputBytes = Data()
    var mixer: DispatchSourceTimer?
    var buffers: [String: [Float]] = [:]
    var sources: [String] = []
    var requests: [String: Recognition] = [:]
    var generation = UUID()
    var origin = 0.0
    var words: [String] = []
    var ready = false
    var useAnalyzer = false
    var appleReady = false
    var cohere: CohereEngine?
    let asrModel: URL
    var startContinuation: CheckedContinuation<Void, Error>?
    var didReceivePCM = false
    var mixerPrimed = false
    var mixedFrames = 0
    var timelineOffset = 0.0
    var closing = false
    var vadEnded = false
    var finishContinuation: CheckedContinuation<[Paragraph], Never>?
    var committed: [Paragraph] = []
    var journalURL: URL?
    var onPartial: ((String, String) -> Void)?
    var onCommit: ((Paragraph) -> Void)?
    var onError: ((String) -> Void)?

    init(project: URL, runtime: URL? = nil, asrModel: URL = SpeechEngineChoice.model) {
        self.project = project; self.asrModel = asrModel
        self.runtime = runtime ?? (Bundle.main.bundleIdentifier == "com.visionhub.locallecture"
            ? Bundle.main.resourceURL?.appendingPathComponent("LocalSpeech") : nil)
    }
    // The Apple engine is prepared even when Cohere is chosen: it takes over
    // without losing audio if the local model cannot start or stops.
    @MainActor func authorize(engine: String = SpeechEngineChoice.saved) async throws {
        let wanted = engine == SpeechEngineChoice.cohere && FileManager.default.fileExists(atPath: asrModel.path)
        appleReady = false
        do { try await authorizeApple(); appleReady = true }
        catch { if !wanted { throw error } }
        guard wanted else { return }
        let loading = Task { try await startCohere() }
        guard appleReady else { return try await loading.value }
        // Never hold up a recording for a slow model load. Apple starts, and
        // the first utterance after the model is ready goes to Cohere.
        await withTaskGroup(of: Void.self) { group in
            let (finished, signal) = AsyncStream<Void>.makeStream()
            Task { [weak self] in
                do { try await loading.value }
                catch where !(error is CancellationError) {
                    self?.onError?("Cohere 2B를 준비하지 못해 Apple 전사로 진행합니다. (" + error.localizedDescription + ")")
                } catch {}
                signal.finish()
            }
            group.addTask { for await _ in finished {} }
            group.addTask { try? await Task.sleep(for: .seconds(3)) }
            await group.next(); group.cancelAll()
        }
    }
    func startCohere() async throws {
        let engine = CohereEngine(queue: queue)
        engine.onFailure = { [weak self] message in
            guard let self, self.cohere === engine else { return }
            self.cohere = nil
            guard !self.closing else { return }
            self.onError?(self.appleReady ? "Cohere 2B가 멈춰 Apple 전사로 이어서 기록합니다. (" + message + ")"
                : "Cohere 2B가 멈췄습니다. 녹음은 계속됩니다. 전사하려면 잠시 멈춘 뒤 다시 시작해 주세요. (" + message + ")")
        }
        let command = try pythonCommand(script: "live_asr.py")
        // Owned before it is ready, so stopping a recording also stops loading.
        queue.sync { self.cohere?.stop(); self.cohere = engine }
        do { try await engine.start(executable: command.executable, arguments: command.arguments + [asrModel.path]) }
        catch { queue.sync { if self.cohere === engine { self.cohere = nil } }; throw error }
    }
    func pythonCommand(script: String) throws -> (executable: URL, arguments: [String]) {
        guard let runtime else {
            // Command-line development only. Installed apps always use LocalSpeech.
            return (project.appendingPathComponent(".venv/bin/python"), ["-u", project.appendingPathComponent(script).path])
        }
        let data = try Data(contentsOf: runtime.appendingPathComponent("runtime.json"))
        guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let executable = config["python_executable"] as? String else { throw failure("음성 실행 설정이 올바르지 않습니다.") }
        // Distributed apps store a path relative to the runtime folder. Isolated
        // Python bypasses the project's online-only .venv.
        return (executable.hasPrefix("/") ? URL(fileURLWithPath: executable) : runtime.appendingPathComponent(executable).standardizedFileURL,
                ["-I", "-S", "-u", runtime.appendingPathComponent("bootstrap.py").path, script])
    }
    func appleStream(text: @escaping @Sendable (String) -> Void, completed: @escaping @Sendable (Error?) -> Void) -> SpeechStream? {
        guard appleReady else { return nil }
        if #available(macOS 26.0, *), useAnalyzer { return AnalyzerStream(words: words, text: text, completed: completed) }
        return DictationStream(words: words, text: text, completed: completed)
    }
    @MainActor private func authorizeApple() async throws {
        if #available(macOS 26.0, *) {
            useAnalyzer = try await AnalyzerStream.prepare()
            if useAnalyzer { return }
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR")), recognizer.supportsOnDeviceRecognition else {
            throw failure("이 Mac에서 한국어 기기 내 전사를 지원하지 않습니다.")
        }
        let status = SFSpeechRecognizer.authorizationStatus()
        var permitted = status == .authorized
        if status == .notDetermined {
            permitted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        }
        guard permitted else { throw failure("macOS 음성 인식 권한이 필요합니다. 설정에서 허용해 주세요.") }
        guard recognizer.isAvailable else { throw failure("기기 내 음성 인식이 현재 준비되지 않았습니다. 잠시 후 다시 시작해 주세요.") }
    }
    func failure(_ text: String) -> NSError { NSError(domain: "LiveSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }

    func start(sources: [String], offset: Double, words: [String], journal: URL? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async {
            guard self.process == nil else { continuation.resume(throwing: self.failure("말소리 감지가 이미 실행 중입니다.")); return }
            self.generation = UUID(); self.ready = false; self.closing = false; self.vadEnded = false
            self.sources = sources; self.words = words; self.buffers = [:]; self.outputBytes = Data()
            self.committed = []; self.standardError = Data(); self.startupPhase = "Python 시작"
            self.journalURL = journal; self.startupDiagnostic = journal?.deletingLastPathComponent().appendingPathComponent("speech-startup.json")
            self.startupAt = ProcessInfo.processInfo.systemUptime
            self.origin = self.startupAt-offset
            self.timelineOffset = offset; self.didReceivePCM = false; self.mixerPrimed = false; self.mixedFrames = 0
            self.startContinuation = continuation
            let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
            do {
                let command = try self.pythonCommand(script: "live_vad.py")
                process.executableURL = command.executable; process.arguments = command.arguments
                process.standardInput = input; process.standardOutput = output; process.standardError = errors
                self.process = process; self.input = input.fileHandleForWriting; self.reader = output.fileHandleForReading
                self.errorReader = errors.fileHandleForReading
                let token = self.generation
                errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    self?.queue.async {
                        guard let self, token == self.generation else { return }
                        if data.isEmpty { self.errorReader?.readabilityHandler = nil; return }
                        self.standardError.append(data)
                        self.standardError = Data(self.standardError.suffix(8192))
                    }
                }
                output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    self?.queue.async {
                        guard let self, token == self.generation else { return }
                        if data.isEmpty {
                            self.reader?.readabilityHandler = nil; self.vadEnded = true
                            if self.startContinuation != nil { self.failStart("말소리 감지 프로세스가 준비 중 종료됐습니다."); return }
                            if !self.closing { self.onError?("말소리 검사 프로세스가 종료됐습니다.") }
                            self.settle(); return
                        }
                        self.outputBytes.append(data)
                        while let end = self.outputBytes.firstIndex(of: 10) {
                            let line = Data(self.outputBytes[..<end]); self.outputBytes.removeSubrange(...end)
                            if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { self.receive(event, token: token) }
                        }
                    }
                }
                try process.run()
                self.startupRecord("loading")
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now()+0.05, repeating: .milliseconds(50))
                timer.setEventHandler { [weak self] in self?.tick() }; self.mixer = timer; timer.resume()
                self.queue.asyncAfter(deadline: .now()+30) { [weak self] in
                    guard let self, token == self.generation, self.startContinuation != nil else { return }
                    self.failStart("말소리 감지 준비 시간이 초과됐습니다.")
                }
            } catch { self.failStart(error.localizedDescription) }
        } }
    }
    func startupRecord(_ state: String, error: String = "") {
        guard let startupDiagnostic else { return }
        let value: [String: Any] = ["state": state, "stage": startupPhase,
            "elapsed_seconds": ProcessInfo.processInfo.systemUptime-startupAt,
            "at": Date().timeIntervalSince1970, "pid": process?.processIdentifier ?? 0,
            "runtime": runtime?.path ?? project.path, "error": error,
            "stderr_tail": String(decoding: standardError, as: UTF8.self)]
        try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: startupDiagnostic, options: .atomic)
    }
    func failStart(_ message: String) {
        guard let waiting = startContinuation else { return }
        startContinuation = nil
        let text = message + " (단계: " + startupPhase + ")"
        startupRecord("failed", error: text)
        stopWorker()
        waiting.resume(throwing: failure(text))
    }
    func ingest(source: String, samples: [Float]) {
        queue.async {
            guard !self.closing else { return }
            if !self.didReceivePCM {
                self.origin = ProcessInfo.processInfo.systemUptime-self.timelineOffset-Double(samples.count)/16000
                self.didReceivePCM = true
            }
            self.buffers[source, default: []].append(contentsOf: samples)
            if self.buffers[source]!.count > 3200 { self.buffers[source] = Array(self.buffers[source]!.suffix(3200)) }
        }
    }
    func tick(flush: Bool = false) {
        guard ready, didReceivePCM, !closing, !sources.isEmpty else { return }
        if !mixerPrimed {
            // Absorb callback jitter before the first frame. Without this,
            // a 10 ms capture packet could be padded to 50 ms on the first
            // tick and insert avoidable gaps into otherwise clean speech.
            guard flush || buffers.values.contains(where: { $0.count >= 1600 }) else { return }
            mixerPrimed = true
        }
        var mixed = [Float](repeating: 0, count: 800)
        for source in sources {
            let values = buffers[source] ?? []
            let count = min(800, values.count)
            for index in 0..<count { mixed[index] += values[index] }
            buffers[source] = Array(values.dropFirst(count))
        }
        for i in mixed.indices { mixed[i] = max(-1, min(1, mixed[i])) }
        var bytes = Data()
        var size = UInt32(mixed.count*4).littleEndian
        var time = (timelineOffset+Double(mixedFrames)/16000).bitPattern.littleEndian
        mixedFrames += mixed.count
        withUnsafeBytes(of: &size) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &time) { bytes.append(contentsOf: $0) }
        mixed.withUnsafeBytes { bytes.append(contentsOf: $0) }
        do { try input?.write(contentsOf: bytes) }
        catch { onError?("말소리 검사 프로세스 연결이 끊겼습니다."); mixer?.cancel(); mixer = nil }
    }
    func receive(_ event: [String: Any], token: UUID) {
        guard token == generation, let type = event["type"] as? String else { return }
        if type == "loading", startContinuation != nil {
            startupPhase = event["stage"] as? String ?? startupPhase; startupRecord("loading"); return
        }
        if type == "error", startContinuation != nil { failStart(event["message"] as? String ?? "말소리 감지를 준비하지 못했습니다."); return }
        if type == "ready", startContinuation != nil {
            ready = true; startupPhase = "준비 완료"; startupRecord("ready")
            let waiting = startContinuation; startContinuation = nil; waiting?.resume(); return
        }
        guard let id = event["id"] as? String else { return }
        if type == "start" {
            let update: @Sendable (String) -> Void = { [weak self] text in self?.queue.async {
                guard let self, token == self.generation, var item = self.requests[id] else { return }
                item.text = text; self.requests[id] = item; self.onPartial?(id, text)
            } }
            let completed: @Sendable (Error?) -> Void = { [weak self] error in self?.queue.async {
                guard let self, token == self.generation, var item = self.requests[id] else { return }
                item.finalized = error == nil; self.requests[id] = item
                if let error {
                    let code = (error as NSError).code
                    if code != 1110 && code != 216 && !self.closing { self.onError?(error.localizedDescription) }
                }
                if item.ended { self.commit(id, final: item.finalized) }
            } }
            let stream: SpeechStream?
            if let cohere, cohere.alive {
                stream = CohereStream(engine: cohere, text: update, completed: completed) { [weak self] text in
                    self?.appleStream(text: text, completed: completed)
                }
            } else { stream = appleStream(text: update, completed: completed) }
            if let stream { requests[id] = Recognition(stream: stream, start: event["start"] as? Double ?? 0) }
        }
        if let pcm = event["pcm"] as? String, let data = Data(base64Encoded: pcm), let item = requests[id] {
            item.stream.append(data)
        }
        if type == "end", var item = requests[id] {
            item.valid = event["valid"] as? Bool ?? false
            item.end = event["end"] as? Double ?? item.start
            item.ended = true; requests[id] = item; item.stream.finish()
            if item.finalized { commit(id, final: true) }
            queue.asyncAfter(deadline: .now()+(item.stream is CohereStream ? CohereEngine.commitSeconds : 2.5)) { [weak self] in
                guard let self, token == self.generation else { return }
                self.commit(id, final: false)
            }
        }
    }
    func commit(_ id: String, final: Bool) {
        guard let item = requests.removeValue(forKey: id) else { return }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.valid && !text.isEmpty {
            let paragraph = Paragraph(id: id, start: item.start, end: max(item.start, item.end), text: text, draft: !final)
            committed.append(paragraph)
            if let journalURL {
                do { try LectureStore.appendJournal(paragraph, to: journalURL) }
                catch { onError?("확정 전사 저널을 저장하지 못했습니다: " + error.localizedDescription) }
            }
            onCommit?(paragraph)
        }
        onPartial?(id, "")
        item.stream.cancel()
        settle()
    }
    @discardableResult func finish() async -> [Paragraph] {
        await withCheckedContinuation { continuation in queue.async {
            self.finishContinuation = continuation
            self.mixer?.cancel(); self.mixer = nil
            if self.ready && self.didReceivePCM && !self.closing {
                // At most 200 ms per source is buffered. Never allow an
                // inactive/unexpected source or a second finish to spin.
                for _ in 0..<4 where self.sources.contains(where: { !(self.buffers[$0] ?? []).isEmpty }) { self.tick(flush: true) }
            }
            self.closing = true
            try? self.input?.close(); self.input = nil
            self.settle()
            let token = self.generation
            let wait = self.requests.values.contains { $0.stream is CohereStream } || self.cohere != nil ? CohereEngine.commitSeconds+1 : 3.5
            self.queue.asyncAfter(deadline: .now()+wait) {
                guard token == self.generation, self.closing, self.finishContinuation != nil else { return }
                for id in Array(self.requests.keys) { self.commit(id, final: false) }
                self.vadEnded = true; self.settle()
            }
        } }
    }
    func settle() {
        guard closing && vadEnded && requests.isEmpty else { return }
        reader?.readabilityHandler = nil; errorReader?.readabilityHandler = nil
        try? input?.close(); input = nil
        try? reader?.close(); reader = nil; try? errorReader?.close(); errorReader = nil
        if let process, process.isRunning { WorkerLifecycle.stop(process) }
        process = nil; ready = false
        cohere?.stop(); cohere = nil
        let continuation = finishContinuation; finishContinuation = nil; continuation?.resume(returning: committed)
    }
    func cancel() {
        queue.async {
            if let waiting = self.startContinuation {
                self.startContinuation = nil; self.startupRecord("cancelled")
                waiting.resume(throwing: CancellationError())
            }
            self.stopWorker()
        }
    }
    private func stopWorker() {
        generation = UUID(); closing = true; ready = false
        mixer?.cancel(); mixer = nil; reader?.readabilityHandler = nil; errorReader?.readabilityHandler = nil
        try? input?.close(); input = nil
        for item in requests.values { item.stream.cancel() }; requests = [:]
        cohere?.stop(); cohere = nil
        if let process, process.isRunning { WorkerLifecycle.stop(process) }
        process = nil; vadEnded = true; buffers = [:]; outputBytes = Data(); settle()
    }
}
