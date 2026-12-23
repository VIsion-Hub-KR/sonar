import Foundation

enum SpeechEngineChoice {
    static let key = "speechEngine", cohere = "cohere", apple = "apple"
    static var saved: String { UserDefaults.standard.string(forKey: key) ?? cohere }
    static let model = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sonar/models/cohere-transcribe-2.0-Q8_0.gguf")
    static var modelInstalled: Bool { FileManager.default.fileExists(atPath: model.path) }
}

// One local worker serves every utterance of a recording. All state is confined
// to the queue shared with LiveSpeech, so stream calls and replies never race.
final class CohereEngine: @unchecked Sendable {
    let queue: DispatchQueue
    // A frozen worker stops draining its pipe. Blocking writes stay off `queue`
    // so the stall check, Apple fallback and VAD keep running.
    private let writer = DispatchQueue(label: "lecture.cohere.write", qos: .userInitiated)
    private let process = Process()
    private var input: FileHandle?
    private var output: FileHandle?
    private var bytes = Data()
    private var starting: CheckedContinuation<Void, Error>?
    private var streams: [String: CohereStream] = [:]
    private var waitingSince: Double?
    private(set) var alive = false
    private var stopped = false
    var onFailure: ((String) -> Void)?
    static let stallSeconds = 5.0
    // A busy Mac may need over a second for the last pass. LiveSpeech waits
    // longer than this, so Apple still has time to replay the utterance.
    static let finalSeconds = 4.0, commitSeconds = 6.5

    init(queue: DispatchQueue) { self.queue = queue }
    var processIdentifier: Int32 { process.processIdentifier }

    func start(executable: URL, arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async {
            guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
            self.starting = continuation
            let input = Pipe(), output = Pipe()
            self.process.executableURL = executable; self.process.arguments = arguments
            self.process.standardInput = input; self.process.standardOutput = output
            self.process.standardError = FileHandle.nullDevice
            self.input = input.fileHandleForWriting; self.output = output.fileHandleForReading
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                self?.queue.async { self?.read(data) }
            }
            do { try self.process.run() } catch { self.fail(error.localizedDescription); return }
            self.queue.asyncAfter(deadline: .now()+30) { [weak self] in
                if self?.starting != nil { self?.fail("모델 준비 시간이 초과됐습니다.") }
            }
        } }
    }
    private func read(_ data: Data) {
        guard output != nil else { return }
        if data.isEmpty { fail("전사 프로세스가 종료됐습니다."); return }
        bytes.append(data)
        while let end = bytes.firstIndex(of: 10) {
            let line = Data(bytes[..<end]); bytes.removeSubrange(...end)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = event["type"] as? String else { continue }
            waitingSince = nil
            switch type {
            case "ready": alive = true; let waiting = starting; starting = nil; waiting?.resume()
            case "error": fail(event["message"] as? String ?? "전사 모델 오류"); return
            case "skipped": break  // a later preview or the final replaces it
            case "failed":
                // Only this utterance moves to Apple; the engine stays in use.
                guard let id = event["id"] as? String, let stream = streams.removeValue(forKey: id) else { continue }
                NSLog("Sonar: Cohere 2B could not finish one utterance; using Apple for it")
                stream.switchToFallback()
            default:
                guard let id = event["id"] as? String, let stream = streams[id] else { continue }
                stream.receive(event["text"] as? String ?? "")
                if type == "final" { streams[id] = nil; stream.completed(nil) }
            }
        }
    }
    fileprivate func send(_ stream: CohereStream, op: String, pcm: Data = Data()) {
        guard alive else { stream.switchToFallback(); return }
        if op == "cancel" { guard streams.removeValue(forKey: stream.id) != nil else { return } }
        else { streams[stream.id] = stream }
        let now = ProcessInfo.processInfo.systemUptime
        // A live worker answers at least every half second of speech.
        if let waitingSince, now-waitingSince > Self.stallSeconds { fail("전사 모델이 응답하지 않습니다."); return }
        if op != "cancel" && waitingSince == nil { waitingSince = now }
        guard let input, var line = try? JSONSerialization.data(withJSONObject: ["id": stream.id, "op": op, "pcm": pcm.base64EncodedString()]) else { return }
        line.append(10)
        writer.async { [weak self, line] in
            do { try input.write(contentsOf: line) }
            catch { self?.queue.async { if self?.alive == true { self?.fail("전사 프로세스 연결이 끊겼습니다.") } } }
        }
        if op == "end" {
            // No more audio may arrive to trigger the check above.
            queue.asyncAfter(deadline: .now()+Self.finalSeconds) { [weak self, weak stream] in
                guard let self, let stream, self.streams[stream.id] === stream else { return }
                self.fail("전사 모델의 마무리 응답이 늦습니다.")
            }
        }
    }
    private func fail(_ message: String) {
        let active = Array(streams.values), waiting = starting, wasAlive = alive
        starting = nil; stop()
        waiting?.resume(throwing: NSError(domain: "CohereEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
        if wasAlive { onFailure?(message) }
        for stream in active { stream.switchToFallback() }
    }
    // Call on `queue`.
    func stop() {
        stopped = true
        starting?.resume(throwing: CancellationError())
        alive = false; starting = nil; streams = [:]; waitingSince = nil
        output?.readabilityHandler = nil; output = nil
        WorkerLifecycle.stop(process)  // also releases a blocked write
        if let input { writer.async { try? input.close() } }
        input = nil
    }
}

// Keeps the utterance audio so a failed worker never loses speech: the same
// audio is replayed into the Apple engine and recognition continues there.
final class CohereStream: SpeechStream {
    let id = UUID().uuidString
    let engine: CohereEngine
    let text: (String) -> Void
    let completed: (Error?) -> Void
    let makeFallback: (@escaping @Sendable (String) -> Void) -> SpeechStream?
    private var shown = ""
    private var audio = Data()
    private var ended = false, cancelled = false
    private var fallback: SpeechStream?
    init(engine: CohereEngine, text: @escaping (String) -> Void, completed: @escaping (Error?) -> Void,
         fallback: @escaping (@escaping @Sendable (String) -> Void) -> SpeechStream?) {
        self.engine = engine; self.text = text; self.completed = completed; makeFallback = fallback
    }
    fileprivate func receive(_ value: String) { shown = value; text(value) }
    func append(_ data: Data) {
        audio.append(data)
        if let fallback { fallback.append(data) } else { engine.send(self, op: "audio", pcm: data) }
    }
    func finish() {
        ended = true
        if let fallback { fallback.finish() } else { engine.send(self, op: "end") }
    }
    func cancel() {
        cancelled = true
        if let fallback { fallback.cancel() } else if engine.alive { engine.send(self, op: "cancel") }
    }
    fileprivate func switchToFallback() {
        guard fallback == nil, !cancelled else { return }
        // The new engine starts over; do not shorten text already on screen.
        let enough = shown.count*4/5, text = UncheckedText(send: text)
        guard let next = makeFallback({ value in if value.count >= enough { text.send(value) } }) else { return }
        fallback = next; next.append(audio)
        if ended { next.finish() }
    }
}

private struct UncheckedText: @unchecked Sendable { let send: (String) -> Void }
