import AppKit
import SwiftUI

enum AIProvider {
    static let all = ["codex", "claude", "antigravity"]
    static let loginHosts: Set<String> = ["auth.openai.com", "auth0.openai.com", "chatgpt.com", "claude.ai", "platform.claude.com",
                                         "console.anthropic.com", "auth.anthropic.com", "accounts.google.com"]
    static func title(_ key: String) -> String {
        switch key { case "claude": return "Claude Code"; case "antigravity": return "Antigravity"; default: return "Codex" }
    }
    static func accountTitle(_ key: String) -> String {
        switch key { case "claude": return "Claude Code · Claude"; case "antigravity": return "Antigravity · Google"; default: return "Codex · ChatGPT" }
    }
    static func setupURL(_ key: String) -> URL {
        switch key {
        case "claude": return URL(string: "https://code.claude.com/docs/en/setup")!
        case "antigravity": return URL(string: "https://antigravity.google")!
        default: return URL(string: "https://developers.openai.com/codex/cli")!
        }
    }
}

struct AIModelSelection: Codable, Equatable {
    var provider: String
    var model: String
    // Empty effort keeps the bridge default (low for Codex/Claude).
    var effort: String = ""
    static let terra = AIModelSelection(provider: "codex", model: "gpt-6.1-terra")
    static let sol = AIModelSelection(provider: "codex", model: "gpt-6.1-sol")
    static func defaultModel(for provider: String) -> String { provider == "codex" ? terra.model : "" }
}

extension AIModelSelection {
    // Saved routes from before effort selection have no effort key.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decode(String.self, forKey: .provider)
        model = try values.decode(String.self, forKey: .model)
        effort = try values.decodeIfPresent(String.self, forKey: .effort) ?? ""
    }
}

enum AIEffort {
    static let fallback: [String: [String]] = ["codex": ["low", "medium", "high", "xhigh", "max"], "claude": ["low", "medium", "high", "xhigh", "max"]]
    static func supported(_ provider: String) -> Bool { provider != "antigravity" }
    static func title(_ value: String) -> String {
        switch value {
        case "": return "기본 · 낮음"
        case "minimal": return "최소"
        case "low": return "낮음"
        case "medium": return "보통"
        case "high": return "높음"
        case "xhigh": return "매우 높음"
        case "max": return "최대"
        case "ultra": return "울트라"
        default: return value
        }
    }
    // Levels the account reports for the model; the account default model
    // offers the levels shared by every listed model.
    @MainActor static func options(_ connections: AIConnections, provider: String, model: String) -> [String] {
        let models = connections.accounts[provider]?.models ?? []
        if let found = models.first(where: { $0.id == model }), let efforts = found.efforts, !efforts.isEmpty { return efforts }
        let lists = models.compactMap(\.efforts).filter { !$0.isEmpty }
        guard let first = lists.first else { return fallback[provider] ?? [] }
        return first.filter { level in lists.allSatisfy { $0.contains(level) } }
    }
}

enum AIModelTask: String, CaseIterable, Identifiable {
    case summary, questions, document, chat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .summary: return "실시간·누적 요약 / 화면 분석"
        case .questions: return "추천 질문"
        case .document: return "최종 문서"
        case .chat: return "AI 대화"
        }
    }
}

struct AIModelRoutes: Codable, Equatable {
    static let defaultsKey = "assistantTaskModels.v1"
    var overrides: [String: AIModelSelection] = [AIModelTask.questions.rawValue: .sol,
                                               AIModelTask.document.rawValue: .sol,
                                               AIModelTask.chat.rawValue: .sol]
    func selection(for task: AIModelTask, fallback: AIModelSelection) -> AIModelSelection {
        overrides[task.rawValue] ?? fallback
    }
    static func load(from defaults: UserDefaults = .standard) -> AIModelRoutes {
        guard let data = defaults.data(forKey: defaultsKey),
              let routes = try? JSONDecoder().decode(Self.self, from: data) else { return .init() }
        return routes
    }
    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

struct AIModelChoice: Codable, Identifiable {
    let id: String
    let name: String
    let description: String
    let efforts: [String]?
}
struct AIConnectionInfo: Codable {
    let provider: String
    let installed: Bool
    let connected: Bool
    let status: String
    let models: [AIModelChoice]
    let catalogSource: String
}
@MainActor final class AIConnections: ObservableObject {
    @Published var accounts: [String: AIConnectionInfo] = [:]
    @Published var busy: Set<String> = []
    @Published var messages: [String: String] = [:]
    @Published var loginProvider: String?
    @Published var loginURL: URL?
    @Published var loginCode = ""
    let project: URL
    var processes: [String: (UUID, Process, FileHandle)] = [:]
    init(project: URL) { self.project = project }
    func refreshAll() { AIProvider.all.forEach(refresh) }
    func refresh(_ provider: String) { launch(provider, action: "status") }
    func login(_ provider: String) {
        guard loginProvider == nil else { return }
        loginProvider = provider; loginCode = ""; loginURL = nil
        launch(provider, action: "login")
    }
    func launch(_ provider: String, action: String) {
        guard processes[provider] == nil else { if action == "login" { loginProvider = nil }; return }
        let process = Process(), output = Pipe(), input = Pipe(), token = UUID()
        AppRuntime.prepare(process, script: "connection_bridge.py", project: project, arguments: ["--provider", provider, "--action", action])
        process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = input
        do { try process.run() }
        catch { messages[provider] = error.localizedDescription; if action == "login" { loginProvider = nil }; return }
        processes[provider] = (token, process, input.fileHandleForWriting)
        busy.insert(provider); messages[provider] = action == "login" ? "브라우저에서 로그인을 완료해 주세요" : "계정과 모델 목록 확인 중…"
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now()+(action == "login" ? 330 : 60)) {
            if process.isRunning { WorkerLifecycle.stop(process) }
        }
        DispatchQueue.global(qos: .utility).async {
            var pending = Data()
            while true {
                let bytes = output.fileHandleForReading.availableData
                if bytes.isEmpty { break }; pending.append(bytes)
                while let end = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<end]); pending.removeSubrange(...end)
                    Task { @MainActor in
                        guard self.processes[provider]?.0 == token else { return }
                        self.receive(line, provider: provider, action: action)
                    }
                }
            }
            process.waitUntilExit()
            Task { @MainActor in
                guard self.processes[provider]?.0 == token else { return }
                self.processes.removeValue(forKey: provider); self.busy.remove(provider)
                if process.terminationStatus != 0 && self.messages[provider]?.contains("확인 중") == true { self.messages[provider] = "연결을 확인하지 못했습니다. 다시 확인해 주세요." }
                if action == "login" { self.loginProvider = nil; self.loginURL = nil; self.loginCode = "" }
            }
        }
    }
    func receive(_ data: Data, provider: String, action: String) {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if row["type"] as? String == "connection", let account = try? JSONDecoder().decode(AIConnectionInfo.self, from: data) {
            accounts[provider] = account; messages[provider] = account.catalogSource; return
        }
        if let message = row["message"] as? String { messages[provider] = message }
        if action == "login", let string = row["url"] as? String, let url = URL(string: string), url.scheme == "https",
           let host = url.host, AIProvider.loginHosts.contains(host) {
            loginURL = url; NSWorkspace.shared.open(url)
        }
    }
    func submitCode() {
        guard let provider = loginProvider, let input = processes[provider]?.2, !loginCode.isEmpty else { return }
        let data = Data((loginCode.trimmingCharacters(in: .whitespacesAndNewlines)+"\n").utf8)
        loginCode = ""
        DispatchQueue.global(qos: .utility).async { try? input.write(contentsOf: data) }
    }
    func cancelLogin() {
        guard let provider = loginProvider else { return }
        if let item = processes.removeValue(forKey: provider), item.1.isRunning { WorkerLifecycle.stop(item.1) }
        busy.remove(provider); messages[provider] = "로그인 대기를 취소했습니다"
        loginProvider = nil; loginURL = nil; loginCode = ""
    }
    func cleanup() {
        for item in processes.values where item.1.isRunning { WorkerLifecycle.stop(item.1) }
        processes.removeAll(); busy = []; loginCode = ""; loginURL = nil; loginProvider = nil
    }
}

struct AIModelPicker: View {
    @ObservedObject var connections: AIConnections
    let provider: String
    @Binding var selection: String
    var body: some View {
        Picker("모델", selection: $selection) {
            Text("자동 · 계정 기본 모델").tag("")
            ForEach(connections.accounts[provider]?.models ?? []) { model in Text(model.name).tag(model.id) }
            if !selection.isEmpty && !(connections.accounts[provider]?.models.contains(where: { $0.id == selection }) ?? false) { Text(selection).tag(selection) }
        }.accessibilityLabel("사용할 AI 모델")
    }
}

struct AIEffortPicker: View {
    @ObservedObject var connections: AIConnections
    let provider: String
    let model: String
    @Binding var selection: String
    var accessibilityName = "Effort 선택"
    var body: some View {
        if AIEffort.supported(provider) {
            let options = AIEffort.options(connections, provider: provider, model: model)
            Picker("Effort", selection: $selection) {
                Text(AIEffort.title("")).tag("")
                ForEach(options, id: \.self) { Text(AIEffort.title($0)).tag($0) }
                if !selection.isEmpty && !options.contains(selection) { Text(AIEffort.title(selection)).tag(selection) }
            }.accessibilityLabel(accessibilityName)
        } else {
            Text("Antigravity는 모델 이름의 (Low)·(High)로 Effort를 고릅니다.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

// Compact selector for the chat composer. Both accounts use the same menu,
// while the existing settings picker remains available for connection setup.
struct AIChatModelMenu: View {
    @Environment(\.lectureUIScale) private var uiScale
    @ObservedObject var connections: AIConnections
    @Binding var provider: String
    @Binding var selection: String
    var accessibilityName = "AI 모델 선택"
    var selectedLabel: String {
        if selection.isEmpty { return AIProvider.title(provider) + " · 기본 모델" }
        return connections.accounts[provider]?.models.first(where: { $0.id == selection })?.name ?? selection
    }
    func choose(_ key: String, _ id: String) { provider = key; selection = id }
    func choiceLabel(_ name: String, key: String, id: String) -> some View {
        HStack { Text(name); if provider == key && selection == id { Image(systemName: "checkmark") } }
    }
    var body: some View {
        Menu {
            ForEach(AIProvider.all, id: \.self) { key in
                Section(AIProvider.title(key)) {
                    Button { choose(key, "") } label: { choiceLabel("계정 기본 모델", key: key, id: "") }
                    ForEach(connections.accounts[key]?.models ?? []) { model in
                        Button { choose(key, model.id) } label: { choiceLabel(model.name, key: key, id: model.id) }
                    }
                    if provider == key && !selection.isEmpty && !(connections.accounts[key]?.models.contains(where: { $0.id == selection }) ?? false) {
                        Button { choose(key, selection) } label: { choiceLabel(selection, key: key, id: selection) }
                    }
                }
            }
        } label: {
            Text(selectedLabel + "  ⌄").lineLimit(1).truncationMode(.middle)
                .font(.system(size: 11*uiScale)).foregroundStyle(ink.opacity(0.8))
                .padding(.horizontal, 4*uiScale).padding(.vertical, 4*uiScale)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .accessibilityLabel(accessibilityName).accessibilityValue(selectedLabel)
        .help("사용할 모델: \(selectedLabel)")
    }
}

struct AIConnectionSettings: View {
    @ObservedObject var connections: AIConnections
    @Binding var provider: String
    @Binding var modelName: String
    @Binding var effort: String
    @Binding var taskModels: AIModelRoutes
    @Binding var vocabulary: String
    @Binding var autoAnalysis: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("구독 계정 연결").font(.headline)
            Text("서비스별로 한 번 로그인한 뒤 모델을 선택합니다. 이 Mac의 기존 CLI 로그인도 자동으로 연결됩니다.").font(.system(size: 12)).foregroundStyle(.secondary)
            ForEach(AIProvider.all, id: \.self) { key in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Circle().fill(connections.accounts[key]?.connected == true ? teal : .gray).frame(width: 7, height: 7)
                        Text(AIProvider.accountTitle(key)).font(.system(size: 14, weight: .semibold))
                        Spacer()
                        if connections.busy.contains(key) { ProgressView().controlSize(.small) }
                        Button("다시 확인") { connections.refresh(key) }.disabled(connections.busy.contains(key))
                        Button(connections.accounts[key]?.connected == true ? "OAuth 다시 연결" : "OAuth 연결") { connections.login(key) }
                            .disabled(connections.busy.contains(key) || connections.loginProvider != nil || connections.accounts[key]?.installed == false)
                    }
                    Text(connections.accounts[key]?.status ?? "연결 상태를 확인합니다").font(.system(size: 12)).foregroundStyle(teal)
                    if let message = connections.messages[key] { Text(message).font(.system(size: 11)).foregroundStyle(.secondary) }
                    if connections.accounts[key]?.installed == false {
                        Link("공식 CLI 설치 안내", destination: AIProvider.setupURL(key))
                    }
                }.padding(14).background(.white, in: RoundedRectangle(cornerRadius: 10))
            }
            if let login = connections.loginProvider {
                VStack(alignment: .leading, spacing: 10) {
                    Text("브라우저에서 로그인하면 자동으로 연결됩니다.").font(.system(size: 12, weight: .medium))
                    HStack {
                        if let url = connections.loginURL { Button("로그인 페이지 열기") { NSWorkspace.shared.open(url) } }
                        Button("로그인 취소") { connections.cancelLogin() }
                    }
                    if login != "codex" {
                        HStack {
                            SecureField("브라우저에 코드가 표시된 경우에만 붙여넣기", text: $connections.loginCode).textFieldStyle(.roundedBorder)
                            Button("코드 전달") { connections.submitCode() }.disabled(connections.loginCode.isEmpty)
                        }
                    }
                }.padding(14).background(teal.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
            Divider()
            Text("기본 모델").font(.headline)
            Picker("사용할 서비스", selection: $provider) { ForEach(AIProvider.all, id: \.self) { Text(AIProvider.title($0)).tag($0) } }
            AIModelPicker(connections: connections, provider: provider, selection: $modelName)
            AIEffortPicker(connections: connections, provider: provider, model: modelName, selection: $effort)
            DisclosureGroup("모델 ID 직접 입력") { TextField("모델 ID", text: $modelName).textFieldStyle(.roundedBorder) }.font(.system(size: 11))
            Text("작업별 모델").font(.headline)
            ForEach(AIModelTask.allCases) { task in
                AITaskModelRow(connections: connections, task: task, routes: $taskModels,
                               fallback: AIModelSelection(provider: provider, model: modelName, effort: effort))
            }
            Text("Effort가 높을수록 답이 깊어지지만 느려지고 구독 사용량을 더 씁니다. 제목에는 기본 모델을 사용합니다. 작업 중인 요청은 시작할 때의 모델로 마치고, 변경은 다음 요청부터 적용합니다.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("누적 요약과 추천 질문 자동 갱신", isOn: $autoAnalysis)
            TextField("전사에 참고할 용어·이름 (쉼표로 구분 · Apple 전사에만 적용)", text: $vocabulary).textFieldStyle(.roundedBorder)
            Text("질문·요약은 선택한 모델과 구독 사용량을 사용합니다. 음성은 이 Mac에서 전사합니다. 로그인 정보는 공식 CLI가 보관합니다.").font(.system(size: 11)).foregroundStyle(.secondary)
        }.task { connections.refreshAll() }
    }
}

struct AITaskModelRow: View {
    @ObservedObject var connections: AIConnections
    let task: AIModelTask
    @Binding var routes: AIModelRoutes
    let fallback: AIModelSelection
    var selected: AIModelSelection { routes.selection(for: task, fallback: fallback) }
    var usesDefault: Binding<Bool> {
        Binding(get: { routes.overrides[task.rawValue] == nil }, set: { inherit in
            if inherit { routes.overrides.removeValue(forKey: task.rawValue) }
            else { routes.overrides[task.rawValue] = fallback }
        })
    }
    var effort: Binding<String> {
        Binding(get: { selected.effort }, set: { value in
            var choice = selected; choice.effort = value; routes.overrides[task.rawValue] = choice
        })
    }
    // One "Model" picker across services; tag is provider + newline + model ID.
    var modelChoice: Binding<String> {
        Binding(get: { selected.provider + "\n" + selected.model }, set: { value in
            let parts = value.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 else { return }
            var choice = selected
            if parts[0] != choice.provider { choice.effort = "" }
            choice.provider = parts[0]; choice.model = parts[1]; routes.overrides[task.rawValue] = choice
        })
    }
    var modelPicker: some View {
        Picker("Model", selection: modelChoice) {
            ForEach(AIProvider.all, id: \.self) { key in
                Section(AIProvider.title(key)) {
                    Text(AIProvider.title(key) + " · 기본 모델").tag(key + "\n")
                    ForEach(connections.accounts[key]?.models ?? []) { model in Text(model.name).tag(key + "\n" + model.id) }
                    if selected.provider == key && !selected.model.isEmpty
                        && !(connections.accounts[key]?.models.contains(where: { $0.id == selected.model }) ?? false) {
                        Text(selected.model).tag(key + "\n" + selected.model)
                    }
                }
            }
        }.accessibilityLabel(task.title + " 모델 선택")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(task.title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("기본 모델 사용", isOn: usesDefault).toggleStyle(.checkbox)
                    .accessibilityLabel(task.title + " 기본 모델 사용")
            }
            HStack {
                modelPicker.frame(maxWidth: 300)
                AIEffortPicker(connections: connections, provider: selected.provider, model: selected.model, selection: effort,
                               accessibilityName: task.title + " Effort 선택").frame(maxWidth: 230)
                Spacer()
            }.disabled(usesDefault.wrappedValue)
        }.padding(12).background(.white, in: RoundedRectangle(cornerRadius: 10))
    }
}
