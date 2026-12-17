import AppKit
import Darwin
import SwiftUI

// Optional follow-up after a final document is saved. A local build runs
// post_document_hook.py from the project folder when that file exists; the
// script owns what happens and reports through post-document-hook.json.
// Runs once per save (no polling). Distributed builds never run it.
struct PostDocumentHookState: Codable, Equatable {
    var sessionID: String
    var state: String
    var label: String?
    var url: String?
    var error: String?
    var pid: Int32?
    var updatedAt: Double?
    // Progress written by the script while it runs; the bar is an estimate from past sends.
    var step: String?
    var startedAt: Double?
    var expectedSeconds: Double?
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", state, label, url, error, pid, updatedAt = "updated_at", step
        case startedAt = "started_at", expectedSeconds = "expected_seconds"
    }
}

enum PostDocumentHook {
    static let script = "post_document_hook.py"
    static let stateFile = "post-document-hook.json"
    static let labelsFile = "post_document_hook_labels.json"

    // Button wording belongs to the hook owner (a local file next to the script).
    static func label(_ key: String, project: URL) -> String {
        let defaults = ["send": "보내기", "send_help": "이 기록을 보냅니다.", "update": "업데이트",
                        "update_help": "보낸 내용을 지금 내용으로 바꿉니다.", "retry": "다시 보내기"]
        let custom = (try? Data(contentsOf: project.appendingPathComponent(labelsFile)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        return custom[key] ?? defaults[key] ?? key
    }
    // Matches the script's TIMEOUT plus a margin; older "running" states are stale.
    static let staleAfter: Double = 3600 + 300

    // Edit the state file as a dictionary so fields the app does not model survive.
    static func update(_ target: URL, _ change: (inout [String: Any]) -> Void) {
        let url = target.appendingPathComponent(stateFile)
        var value = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        change(&value)
        value["updated_at"] = Date().timeIntervalSince1970
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func isLive(_ value: PostDocumentHookState) -> Bool {
        guard let pid = value.pid, kill(pid, 0) == 0 else { return false }
        return Date().timeIntervalSince1970 - (value.updatedAt ?? 0) < staleAfter
    }
}

@MainActor extension LectureModel {
    var postDocumentHookAvailable: Bool {
        !AppRuntime.distributed && FileManager.default.fileExists(atPath: project.appendingPathComponent(PostDocumentHook.script).path)
    }

    func loadPostDocumentHookState(_ target: URL) -> PostDocumentHookState? {
        guard let data = try? Data(contentsOf: target.appendingPathComponent(PostDocumentHook.stateFile)) else { return nil }
        return try? JSONDecoder().decode(PostDocumentHookState.self, from: data)
    }

    func refreshPostDocumentHook(_ target: URL) {
        postDocumentHook[target.path] = loadPostDocumentHookState(target)
    }

    // force: the manual "update" button rewrites a record already sent, even if unchanged.
    // Without it the script still updates a sent record whose transcript or document changed.
    func runPostDocumentHook(target: URL, force: Bool = false) {
        guard postDocumentHookAvailable else { return }
        guard !postDocumentHookQueue.contains(target) else { return }
        if force { postDocumentHookForced.insert(target.path) }
        if force || loadPostDocumentHookState(target)?.state != "complete" {
            // Persist the queue position so a quit before this record starts is recoverable.
            let sessionID = documentSession(at: target)?.id ?? ""
            PostDocumentHook.update(target) { $0["session_id"] = sessionID; $0["state"] = "queued"; $0["pid"] = NSNull(); $0["error"] = "" }
            refreshPostDocumentHook(target)
        }
        postDocumentHookQueue.append(target)
        if postDocumentHookQueue.count == 1 { startNextPostDocumentHook() }
    }

    private func startNextPostDocumentHook() {
        guard let target = postDocumentHookQueue.first else { return }
        let process = Process()
        process.executableURL = project.appendingPathComponent(".venv/bin/python")
        process.arguments = ["-B", project.appendingPathComponent(PostDocumentHook.script).path, "--run", target.path]
            + (postDocumentHookForced.remove(target.path) != nil ? ["--force"] : [])
        process.currentDirectoryURL = project
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshPostDocumentHook(target)
                self.postDocumentHookQueue.removeAll { $0 == target }
                self.startNextPostDocumentHook()
            }
        }
        do {
            try process.run()
            // The script reports its state and current step through the file; read it
            // while the process runs (Python startup alone can take over a second).
            Task { @MainActor [weak self] in
                while let self, process.isRunning {
                    try? await Task.sleep(for: .seconds(2))
                    self.refreshPostDocumentHook(target)
                }
            }
        } catch {
            postDocumentHook[target.path] = PostDocumentHookState(sessionID: "", state: "failed", label: nil, url: nil,
                                                                  error: error.localizedDescription, pid: nil, updatedAt: nil)
            postDocumentHookQueue.removeAll { $0 == target }
            startNextPostDocumentHook()
        }
    }

    // The hook keeps running if the app quits. On launch, a queued record or a
    // "running" state whose process is gone (or too old) becomes "interrupted"
    // so it can be sent again; a still-live run is watched until it finishes.
    func recoverPostDocumentHooks() {
        guard postDocumentHookAvailable else { return }
        for entry in history {
            guard let value = loadPostDocumentHookState(entry.run) else { continue }
            if value.state == "queued" || (value.state == "running" && !PostDocumentHook.isLive(value)) {
                PostDocumentHook.update(entry.run) {
                    $0["state"] = "interrupted"; $0["pid"] = NSNull()
                    $0["error"] = "앱 종료로 전송이 중단됐습니다. 다시 보내 주세요."
                }
            } else if value.state == "running" {
                watchPostDocumentHook(entry.run)
            }
            refreshPostDocumentHook(entry.run)
        }
    }

    // A run started by an earlier app launch reports only through its state file.
    func watchPostDocumentHook(_ target: URL) {
        Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self.refreshPostDocumentHook(target)
                guard let value = self.postDocumentHook[target.path], value.state == "running" else { return }
                if !PostDocumentHook.isLive(value) {
                    PostDocumentHook.update(target) {
                        $0["state"] = "interrupted"; $0["pid"] = NSNull()
                        $0["error"] = "전송이 중단됐습니다. 다시 보내 주세요."
                    }
                    self.refreshPostDocumentHook(target); return
                }
            }
        }
    }
}

struct PostDocumentHookButton: View {
    @ObservedObject var model: LectureModel
    func text(_ key: String) -> String { PostDocumentHook.label(key, project: model.project) }
    // Sending reads the saved final document, so wait until it is current.
    var canSend: Bool {
        !model.session.document.isEmpty && !model.captureActive && !model.captureBusy && !model.documentBusy
            && !model.postDocumentHookQueue.contains(model.run)
    }
    @ViewBuilder var openButton: some View {
        if let link = model.postDocumentHook[model.run.path]?.url.flatMap(URL.init(string:)) {
            Button { NSWorkspace.shared.open(link) } label: {
                Label(model.postDocumentHook[model.run.path]?.label ?? "열기", systemImage: "arrow.up.right.square")
            }.buttonStyle(.bordered).help(link.absoluteString)
        }
    }
    @State private var notice: String?
    // Resend while a send is queued or running only re-reads the state and says so;
    // a "running" state whose process is gone is sent again.
    func resend() {
        model.refreshPostDocumentHook(model.run)
        let value = model.postDocumentHook[model.run.path]
        if model.postDocumentHookQueue.first == model.run || (value?.state == "running" && value.map(PostDocumentHook.isLive) == true) {
            show("전송 중입니다")
        } else if model.postDocumentHookQueue.contains(model.run) {
            show("전송 대기 중입니다")
        } else {
            model.runPostDocumentHook(target: model.run)
        }
    }
    func show(_ text: String) {
        notice = text
        Task { try? await Task.sleep(for: .seconds(3)); if notice == text { notice = nil } }
    }
    var resendButton: some View {
        Button(action: resend) { Label(text("retry"), systemImage: "arrow.clockwise") }
            .buttonStyle(.bordered).help("전송 중이면 진행 상황만 알려 줍니다.")
    }
    func clock(_ seconds: Double) -> String {
        let value = max(0, Int(seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
    // Determinate bar from elapsed time over the usual send time, held below 95% until done.
    func progress(_ value: PostDocumentHookState) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            // Sends started by an older script have no started_at; their state was written at start.
            let elapsed = (value.startedAt ?? value.updatedAt).map { context.date.timeIntervalSince1970 - $0 } ?? 0
            let expected = max(value.expectedSeconds ?? 900, 60)
            HStack(spacing: 6) {
                ProgressView(value: min(elapsed / expected, 0.95)).progressViewStyle(.linear).frame(width: 120)
                Text("\(value.step ?? "보내는 중") · \(clock(elapsed))").monospacedDigit()
            }.foregroundStyle(.secondary)
                .help("보통 \(clock(expected)) 걸립니다. 막대는 지난 전송 시간으로 잡은 예상치입니다.")
        }
    }
    var body: some View {
        if !model.postDocumentHookAvailable {
            EmptyView()
        } else if let notice {
            Text(notice).foregroundStyle(.orange)
        } else if let value = model.postDocumentHook[model.run.path], value.sessionID.isEmpty || value.sessionID == model.session.id {
            switch value.state {
            case "queued":
                HStack(spacing: 6) {
                    ProgressView().progressViewStyle(.linear).frame(width: 120)
                    Text("보낼 차례 기다리는 중")
                }.foregroundStyle(.secondary)
                resendButton
            case "running":
                progress(value)
                resendButton
            case "complete":
                openButton
                Button { model.runPostDocumentHook(target: model.run, force: true) } label: {
                    Label(text("update"), systemImage: "arrow.triangle.2.circlepath")
                }.buttonStyle(.bordered).help(text("update_help"))
                    .disabled(!canSend)
            default:
                openButton
                Button { model.runPostDocumentHook(target: model.run) } label: {
                    Label(text("retry"), systemImage: "exclamationmark.arrow.circlepath")
                }.buttonStyle(.borderedProminent).tint(.orange)
                    .help(value.error ?? "전송하지 못했습니다")
                    .disabled(!canSend)
            }
        } else if !model.session.document.isEmpty {
            Button { model.runPostDocumentHook(target: model.run) } label: {
                Label(text("send"), systemImage: "paperplane.fill")
            }.buttonStyle(.borderedProminent).help(text("send_help"))
                .disabled(!canSend)
        }
    }
}
