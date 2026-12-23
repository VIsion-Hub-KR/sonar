import Foundation

// Summary, recommendations and titles share a single automatic worker slot.
// Chat/final documents remain interactive; queuing never consumes their timeout.
@MainActor final class AutomaticAIGate {
    static let shared = AutomaticAIGate()
    private var active: UUID?
    private var pending: [(UUID, () -> Void)] = []
    func submit(_ id: UUID, start: @escaping () -> Void) {
        pending.append((id, start)); advance()
    }
    func finish(_ id: UUID) {
        pending.removeAll { $0.0 == id }
        if active == id { active = nil }
        advance()
    }
    private func advance() {
        guard active == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst(); active = next.0; next.1()
    }
}

// The distributed app carries its own Python and bridge scripts and keeps
// records in the user's Library. A local build (projectRoot in config.json)
// keeps using the project folder and its .venv.
enum AppRuntime {
    static let python = Bundle.main.resourceURL?.appendingPathComponent("Python/bin/python3.12")
    static let distributed = python.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false
    static func recordRoot(_ projectRoot: String) -> URL {
        guard projectRoot.isEmpty else { return URL(fileURLWithPath: projectRoot) }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Sonar")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    static func prepare(_ process: Process, script: String, project: URL, arguments: [String]) {
        if distributed, let python, let resources = Bundle.main.resourceURL {
            process.executableURL = python
            // Never write bytecode into the signed bundle or read user packages.
            process.arguments = ["-E", "-s", "-B", "-u", resources.appendingPathComponent("AIBridge/"+script).path] + arguments
        } else {
            process.executableURL = project.appendingPathComponent(".venv/bin/python")
            process.arguments = ["-u", project.appendingPathComponent(script).path] + arguments
        }
        process.currentDirectoryURL = project
    }
}

@MainActor final class AIClient {
    struct Job { let process: Process; let completed: (Result<String, Error>) -> Void }
    var jobs: [UUID: Job] = [:]
    let project: URL
    init(project: URL) { self.project = project }

    @discardableResult func request(provider: String, model: String = "", effort: String = "", prompt: String, images: [URL] = [], timeout: TimeInterval = 150, automatic: Bool = true,
                                   progress: @escaping (String) -> Void = { _ in },
                                   completed: @escaping (Result<String, Error>) -> Void) -> UUID {
        let id = UUID(), process = Process(), output = Pipe(), input = Pipe()
        AppRuntime.prepare(process, script: "ai_bridge.py", project: project,
                           arguments: ["--provider", provider] + (model.isEmpty ? [] : ["--model", model]) + (effort.isEmpty ? [] : ["--effort", effort]) + images.flatMap { ["--image", $0.path] })
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        jobs[id] = Job(process: process, completed: completed)
        let launch = { [weak self] in
        guard let self, self.jobs[id] != nil else { if automatic { AutomaticAIGate.shared.finish(id) }; return }
        process.qualityOfService = automatic ? .utility : .userInitiated
        do { try process.run() }
        catch {
            self.jobs.removeValue(forKey: id)
            if automatic { AutomaticAIGate.shared.finish(id) }
            completed(.failure(error)); return
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now()+timeout) {
            if process.isRunning { WorkerLifecycle.stop(process) }
        }
        DispatchQueue.global(qos: .utility).async {
            do { try input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8)); try input.fileHandleForWriting.close() }
            catch { WorkerLifecycle.stop(process) }
            var pending = Data(), result = "", failure = ""
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<end]); pending.removeSubrange(...end)
                    guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    if let text = event["text"] as? String { result = text; Task { @MainActor in if self.jobs[id] != nil { progress(text) } } }
                    if let error = event["error"] as? String { failure = error }
                }
            }
            process.waitUntilExit()
            let answer: Result<String, Error> = process.terminationStatus == 0 && !result.isEmpty ? .success(result)
                : .failure(NSError(domain: "LectureAI", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey:
                    failure.isEmpty ? "AI 요청이 취소되었거나 응답 시간이 초과됐습니다. CLI 로그인과 구독 사용량을 확인해 주세요." : failure]))
            Task { @MainActor in
                if automatic { AutomaticAIGate.shared.finish(id) }
                guard let job = self.jobs.removeValue(forKey: id) else { return }
                job.completed(answer)
            }
        }
        }
        if automatic { AutomaticAIGate.shared.submit(id, start: launch) } else { launch() }
        return id
    }
    func cancel(_ id: UUID?) {
        guard let id, let job = jobs.removeValue(forKey: id) else { return }
        if job.process.isRunning { WorkerLifecycle.stop(job.process) }
        else { AutomaticAIGate.shared.finish(id) }
    }
    func cancelAll() { for id in Array(jobs.keys) { cancel(id) } }
}
