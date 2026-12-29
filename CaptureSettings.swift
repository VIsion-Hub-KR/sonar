import SwiftUI

struct CaptureSettingsView: View {
    @ObservedObject var model: LectureModel
    @State private var display = ""
    @State private var microphone = "builtin"
    @State private var system = true
    @State private var echoCancellation = true
    @State private var openOnMain = true
    @State private var lowLoad = true
    @State private var speechEngine = SpeechEngineChoice.cohere
    @State private var provider = "codex"
    @State private var vocabulary = ""
    @State private var autoAnalysis = true
    @State private var screenSummaries = true
    @State private var questionContext = ""
    @State private var learningGoal = ""
    @State private var settingsTab = "capture"
    @State private var openedG2 = false
    @State private var draftModels: [String: String] = [:]
    @State private var draftEfforts: [String: String] = [:]
    @State private var taskModels = AIModelRoutes()
    var effortBinding: Binding<String> { Binding(get: { draftEfforts[provider] ?? "" }, set: { draftEfforts[provider] = $0 }) }
    var modelBinding: Binding<String> { Binding(get: { draftModels[provider] ?? AIModelSelection.defaultModel(for: provider) }, set: { draftModels[provider] = $0 }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("설정", systemImage: "gearshape").font(.system(size: 22, weight: .bold)).foregroundStyle(ink)
                Spacer()
                if settingsTab != "g2" {
                    Button("새로고침") { model.refreshDevices() }.disabled(model.captureBusy)
                }
            }
            SegmentedTabs(title: "설정 종류", tags: ["capture", "ai", "context", "g2"], labels: ["화면·소리", "AI 연결·모델", "내 맥락", "Even G2"],
                          selection: settingsTab) { settingsTab = $0 }.equatable()
            ScrollView {
              VStack(alignment: .leading, spacing: 20) {
                if settingsTab == "capture" {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("기본 설정 (주 모니터에 열기)", isOn: $openOnMain)
                    .toggleStyle(.checkbox).font(.system(size: 16, weight: .semibold))
                    .padding(.bottom, 8)
                Label("분석할 화면", systemImage: "display").font(.headline)
                DisplayArrangement(displays: model.displays, selection: $display)
                Text(model.displays.first(where: { $0.id == display })?.label ?? "배치도에서 화면을 선택해 주세요")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(teal)
                Text("실제 배치에서 화면을 클릭하세요. ★ 주 모니터 · 파란색은 분석할 화면입니다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Text("선택한 모니터의 화면을 분석합니다. Sonar 창은 화면 분석에서 제외됩니다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("화면과 음성을 함께 요약", isOn: $screenSummaries)
                Text("하단 화면 캡처가 켜져 있으면 5초마다 화면을 확인하고 변경된 화면을 저장합니다. 구간별 대표 이미지를 전사와 함께 선택한 AI에 보내 슬라이드·도표를 요약합니다.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label("소리", systemImage: "waveform").font(.headline)
                Picker("마이크", selection: $microphone) {
                    Text(model.microphones.first(where: { $0.builtIn })?.name ?? "내장 마이크 우선 · 없으면 기본 입력").tag("builtin")
                    Text("사용 안 함").tag("none")
                    if !["builtin", "none"].contains(microphone) && !model.microphones.contains(where: { $0.id == microphone }) {
                        Text("연결 해제된 마이크").tag(microphone)
                    }
                    ForEach(model.microphones) { mic in Text(mic.name + (mic.builtIn ? " · 직접 선택" : "")).tag(mic.id) }
                }
                Toggle("컴퓨터에서 나는 소리도 함께 듣기", isOn: $system)
                Toggle("스피커 소리 중복 제거", isOn: $echoCancellation)
                    .disabled(!system || microphone == "none")
                Text("스피커 소리가 마이크로 다시 들어오는 것을 줄입니다. 내 목소리와 컴퓨터 소리는 함께 기록합니다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("기본값은 맥북 내장 마이크 + 컴퓨터 소리입니다. 마이크와 컴퓨터 소리는 각각 켜고 끌 수 있습니다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("\(model.microphoneName)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label("전사", systemImage: "text.quote").font(.headline)
                Picker("전사 엔진", selection: $speechEngine) {
                    Text("Cohere 2B").tag(SpeechEngineChoice.cohere)
                    Text("Apple 기본 전사").tag(SpeechEngineChoice.apple)
                }
                Text(SpeechEngineChoice.modelInstalled
                     ? "두 엔진 모두 이 Mac에서 전사합니다. Cohere 2B가 멈추면 Apple 전사로 이어집니다. 음성 파일 가져오기는 Apple 전사를 사용합니다."
                     : "이 Mac에 Cohere 2B 모델 파일이 없습니다. 지금은 Apple 전사를 사용합니다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
                } else if settingsTab == "ai" {
                    AIConnectionSettings(connections: model.connections, provider: $provider, modelName: modelBinding, effort: effortBinding, taskModels: $taskModels, vocabulary: $vocabulary, autoAnalysis: $autoAnalysis)
                } else if settingsTab == "g2" {
                    EvenG2Settings(link: model.evenG2)
                        .onAppear {
                            guard !openedG2 else { return }
                            openedG2 = true
                            model.evenG2.prepare(model)
                        }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("내 일과 관심", systemImage: "person.crop.circle").font(.headline)
                        Text("강의 원리를 어떤 일과 판단에 연결하고 싶은지 적어두세요.").font(.system(size: 12)).foregroundStyle(.secondary)
                        TextEditor(text: $questionContext).font(.system(size: 13)).frame(height: 230)
                            .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.25)))
                            .accessibilityLabel("질문 추천에 사용할 내 맥락")
                            .onChange(of: questionContext) { questionContext = String(questionContext.prefix(4000)) }
                        Text("\(questionContext.count) / 4000자 · 모든 기록에 사용").font(.system(size: 10)).foregroundStyle(.secondary)
                        Divider()
                        Label("이 강의에서 얻고 싶은 것", systemImage: "target").font(.headline)
                        TextField("예: 교육·커뮤니티 사업의 다음 병목과 검증 실험", text: $learningGoal, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...4)
                            .accessibilityLabel("이 강의의 학습 목표")
                            .onChange(of: learningGoal) { learningGoal = String(learningGoal.prefix(600)) }
                        Text("이 목표는 현재 기록에만 저장합니다.").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text("맥락과 목표는 추천 질문·AI 대화 때 선택한 모델에 함께 전달됩니다. 강의 요약에는 섞지 않습니다.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
              }.padding(.vertical, 4).padding(.trailing, 8)
            }.frame(height: 510)
            if settingsTab != "g2" {
                HStack {
                    Button("화면·소리 권한") { model.openPermissions() }
                    Button("마이크 권한") { model.openPermissions(microphone: true) }
                    Button("음성 인식 권한") { model.openPermissions(speech: true) }
                    Spacer()
                }
            }
            if !model.settingsError.isEmpty {
                Text(model.settingsError).font(.system(size: 12)).foregroundStyle(.orange)
            }
            HStack {
                Text(settingsTab == "g2" ? "Even G2 조작은 즉시 반영됩니다. 설정을 닫아도 연결은 유지됩니다." :
                     (model.captureActive ? "화면·소리·전사 엔진을 바꿀 때만 입력을 다시 연결합니다." : "적용 후 시작을 누르면 수집합니다."))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("취소") { model.settingsError = ""; model.showSettings = false }.keyboardShortcut(.cancelAction)
                Button(model.captureBusy ? "적용 중…" : "적용") {
                    let modelName = draftModels[provider] ?? AIModelSelection.defaultModel(for: provider)
                    for (key, value) in draftModels { UserDefaults.standard.set(value, forKey: "assistantModel."+key) }
                    for (key, value) in draftEfforts { UserDefaults.standard.set(value, forKey: "assistantEffort."+key) }
                    model.provider = provider; model.modelName = modelName; model.effortName = draftEfforts[provider] ?? ""; model.vocabulary = vocabulary; model.autoAnalysis = autoAnalysis
                    model.taskModels = taskModels
                    model.screenSummaries = screenSummaries
                    let contextChanged = model.questionContext != questionContext || (model.session.learningGoal ?? "") != learningGoal
                    model.questionContext = questionContext; model.session.learningGoal = learningGoal
                    Task {
                        await model.applySettings(display: display, microphone: microphone, system: system, openOnMain: openOnMain, lowLoad: true, echoCancellation: echoCancellation, speechEngine: speechEngine)
                        if contextChanged { model.cancelRecommendations(); model.requestRecommendations(force: true) }
                    }
                }.keyboardShortcut(.defaultAction).disabled(model.captureBusy || model.displays.isEmpty)
            }
        }
        .padding(26).frame(width: 740).disabled(model.captureBusy || model.inputToggleBusy || model.microphoneToggleBusy)
        .onAppear {
            display = model.selectedDisplay; microphone = model.selectedMicrophone; system = model.systemAudio
            echoCancellation = model.echoCancellation; speechEngine = model.speechEngine
            openOnMain = model.openOnMainDisplay
            lowLoad = model.lowLoad
            provider = model.provider; vocabulary = model.vocabulary; autoAnalysis = model.autoAnalysis
            screenSummaries = model.screenSummaries
            questionContext = model.questionContext; learningGoal = model.session.learningGoal ?? ""
            draftModels = ["codex": UserDefaults.standard.string(forKey: "assistantModel.codex") ?? "", "claude": UserDefaults.standard.string(forKey: "assistantModel.claude") ?? ""]
            draftModels[provider] = model.modelName
            draftEfforts = Dictionary(uniqueKeysWithValues: AIProvider.all.map { ($0, UserDefaults.standard.string(forKey: "assistantEffort."+$0) ?? "") })
            draftEfforts[provider] = model.effortName
            taskModels = model.taskModels
            model.settingsError = ""
        }
    }
}

struct DisplayArrangement: View {
    let displays: [DisplayChoice]
    @Binding var selection: String

    var body: some View {
        GeometryReader { geometry in
            let minX = displays.map(\.x).min() ?? 0
            let minY = displays.map(\.y).min() ?? 0
            let maxX = displays.map { $0.x + $0.layoutWidth }.max() ?? 1
            let maxY = displays.map { $0.y + $0.layoutHeight }.max() ?? 1
            let scale = min((geometry.size.width - 36) / max(1, maxX - minX),
                            (geometry.size.height - 36) / max(1, maxY - minY))
            let offsetX = (geometry.size.width - (maxX - minX) * scale) / 2
            let offsetY = (geometry.size.height - (maxY - minY) * scale) / 2
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 16).fill(Color(red: 0.94, green: 0.95, blue: 0.97))
                ForEach(displays) { screen in
                    let chosen = selection == screen.id
                    Button { selection = screen.id } label: {
                        VStack(spacing: 2) {
                            Text(screen.name == "Built-in Retina Display" ? "내장 Retina\n디스플레이" : screen.name)
                                .lineLimit(3).multilineTextAlignment(.center).minimumScaleFactor(0.65)
                            if screen.isMain { Text("★").font(.system(size: 12, weight: .bold)) }
                        }
                        .font(.system(size: 12, weight: chosen ? .bold : .medium))
                        .foregroundStyle(chosen ? Color(red: 0.04, green: 0.23, blue: 0.40) : .secondary)
                        .padding(4)
                        .frame(width: max(24, screen.layoutWidth * scale - 3), height: max(24, screen.layoutHeight * scale - 3))
                        .background(chosen ? Color(red: 0.87, green: 0.93, blue: 0.99) : .white,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(chosen ? Color(red: 0.04, green: 0.23, blue: 0.40) : Color.gray.opacity(0.45), lineWidth: chosen ? 3 : 1.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(screen.name + (screen.isMain ? " · 주 모니터" : "") + (chosen ? " · 선택됨" : ""))
                    .accessibilityValue(chosen ? "선택됨" : "선택 안 됨")
                    .help(screen.label)
                    .offset(x: offsetX + (screen.x - minX) * scale + 1.5, y: offsetY + (screen.y - minY) * scale + 1.5)
                }
                if displays.isEmpty { Text("연결된 화면이 없습니다").foregroundStyle(.secondary).frame(width: geometry.size.width, height: geometry.size.height) }
            }
        }.frame(height: 250)
    }
}
