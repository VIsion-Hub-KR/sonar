import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum RecordDate {
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy년 M월 d일(EEE) HH:mm"
        return formatter
    }()
    static func label(_ timestamp: TimeInterval) -> String {
        formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}

struct CaptureMeterView: View {
    @ObservedObject var meter: CaptureMeter
    var body: some View {
        ProgressView(value: min(1, meter.level * 2)).tint(teal).help("입력 음량")
    }
}

struct RecordingFilesView: View {
    let run: URL
    let active: Bool
    @Environment(\.dismiss) var dismiss
    @State var files: [URL] = []
    func refresh() {
        files = ((try? FileManager.default.contentsOfDirectory(at: run.appendingPathComponent("recordings"), includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "mp3"].contains($0.pathExtension) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func label(_ file: URL) -> String {
        let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file.deletingPathExtension().appendingPathExtension("json")))) as? [String: Any]
        let start = meta?["start"] as? Double ?? 0
        if file.pathExtension == "mp3" { return timeLabel(start) + "부터 · " + timeLabel(max(0, (meta?["end"] as? Double ?? start)-start)) + " · MP3" }
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.doubleValue ?? 44
        return timeLabel(start) + "부터 · " + timeLabel(max(0, bytes-44)/32_000)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("녹음본").font(.title2.bold()); Spacer(); Button("새로고침") { refresh() }; Button("닫기") { dismiss() } }
            Text("마이크와 컴퓨터 소리를 함께 저장합니다. 최종 문서를 저장하면 화면 이미지는 지우고 녹음본은 64k MP3로 줄여 보관합니다.").font(.callout).foregroundStyle(.secondary)
            if files.isEmpty { Text("저장된 녹음본이 없습니다. 2026-12-18 이전에 최종 문서를 저장한 기록은 녹음본이 정리됐습니다.").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(files, id: \.path) { file in
                        HStack {
                            Image(systemName: "waveform").foregroundStyle(teal)
                            VStack(alignment: .leading, spacing: 4) { Text(label(file)).font(.headline); Text(file.lastPathComponent).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Button("재생") { NSWorkspace.shared.open(file) }
                            Button("파일 보기") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        }.padding(12).background(paper, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            if active { Text("녹음 중입니다. 최신 길이는 새로고침으로 확인하세요.").font(.caption).foregroundStyle(teal) }
            if !files.isEmpty { Button("녹음 폴더 열기") { NSWorkspace.shared.open(run.appendingPathComponent("recordings")) } }
        }.padding(24).frame(width: 640, height: 420).onAppear { refresh() }
    }
}
struct DeletedRecordsView: View {
    @ObservedObject var model: LectureModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("휴지통").font(.title2.bold()); Spacer(); Button("닫기") { dismiss() } }
            Text("삭제한 기록의 전사·요약·녹음을 함께 복원할 수 있습니다.").foregroundStyle(.secondary)
            if model.deletedHistory.isEmpty { Text("휴지통이 비어 있습니다.").foregroundStyle(.secondary) }
            List(model.deletedHistory) { entry in
                HStack { VStack(alignment: .leading) { Text(entry.session.title); Text("\(entry.session.paragraphs.count)개 문단 · \(timeLabel(entry.session.elapsed))").font(.caption).foregroundStyle(.secondary) }; Spacer(); Button("복원") { model.restoreDeleted(entry) }.accessibilityLabel(entry.session.title+" 복원") }
            }
            if !model.captureError.isEmpty { Text(model.captureError).font(.caption).foregroundStyle(.orange) }
        }.padding(24).frame(width: 620, height: 400)
    }
}

let ink = Color(red: 0.10, green: 0.16, blue: 0.20)
let teal = Color(red: 0.04, green: 0.42, blue: 0.37)
let paper = Color(red: 0.965, green: 0.97, blue: 0.955)

// Keep the canvas finite while rendering native text at its actual zoomed size.
struct ZoomedRecordingView: View {
    @ObservedObject var model: LectureModel
    var body: some View {
        LectureZoomCanvas(scale: CGFloat(model.readingZoom)) { RecordingView(model: model) }
        .frame(minWidth: 1120, minHeight: 740)
        .background(paper)
    }
}

struct RecordingView: View {
    @ObservedObject var model: LectureModel
    @Environment(\.lectureUIScale) private var uiScale
    var scaledControlSize: ControlSize { uiScale >= 1.4 ? .large : uiScale < 0.8 ? .mini : .small }
    @State var editing: Paragraph?
    @State var sidebarVisible = true
    @State var historySearch = ""
    @State var showPreviousQuestions = false
    @State var showRecordings = false
    @State var showScreenContext = false
    @State var pendingDeletion: HistoryEntry?
    @State var showDeleted = false
    @AppStorage("liveTranscriptExpanded") var liveTranscriptExpanded = true
    @AppStorage("assistantPanelRatio") var assistantPanelRatio = 0.30
    @AppStorage("historySidebarWidth") var historySidebarWidth = 220.0
    // Sidebar keeps 180pt and leaves room for the record (340pt) and AI panel (280pt).
    func sidebarWidth(in total: CGFloat) -> CGFloat {
        let upper = max(180*uiScale, min(480*uiScale, total - 9*uiScale - 349*uiScale - 280*uiScale))
        return min(max(180*uiScale, CGFloat(historySidebarWidth)*uiScale), upper)
    }
    func assistantWidth(in available: CGFloat) -> CGFloat {
        min(max(280*uiScale, available * CGFloat(assistantPanelRatio)), max(280*uiScale, available - 349*uiScale))
    }
    var body: some View {
        VStack(spacing: 0*uiScale) {
            header
            Divider()
            GeometryReader { geometry in
            let leftWidth = sidebarWidth(in: geometry.size.width)
            let available = geometry.size.width - (sidebarVisible ? leftWidth+9*uiScale : 0)
            let rightWidth = assistantWidth(in: available)
            HStack(alignment: .top, spacing: 0*uiScale) {
                if sidebarVisible {
                    sidebar.frame(width: leftWidth, height: geometry.size.height)
                    ColumnResizeDivider(help: "좌우로 드래그해 기록 목록의 너비를 조절합니다", label: "기록 목록 너비 조절") { delta in
                        historySidebarWidth = Double(sidebarWidth(in: geometry.size.width) + delta) / Double(uiScale)
                        historySidebarWidth = Double(sidebarWidth(in: geometry.size.width) / uiScale)
                    }.frame(width: 9*uiScale, height: geometry.size.height)
                }
                if let preview = model.previewEntry {
                    previewPane(preview.session)
                        .frame(width: available, height: geometry.size.height)
                } else {
                    livePanels(available: available, rightWidth: rightWidth, height: geometry.size.height)
                }
            }
            }
        }
        .fileImporter(isPresented: $model.showAudioImporter, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): Task { await model.importAudio(url) }
            case .failure(let error): model.captureError = "파일을 선택하지 못했습니다: " + error.localizedDescription
            }
        }
        .background(paper).foregroundStyle(ink)
        .overlay(alignment: .bottom) { CopyFeedbackToast(feedback: model.copyFeedback) }
        .alert("기록 링크를 열지 못했습니다", isPresented: Binding(get: { model.recordLinkError != nil }, set: { if !$0 { model.recordLinkError = nil } })) {
            Button("확인") { model.recordLinkError = nil }
        } message: { Text(model.recordLinkError ?? "") }
        .sheet(isPresented: $model.showSettings) {
            CaptureSettingsView(model: model).dismissSheetOnOutsideClick(enabled: !model.captureBusy) {
                model.settingsError = ""; model.showSettings = false
            }
        }
        .sheet(isPresented: $model.showHistory) {
            historySheet.dismissSheetOnOutsideClick { model.showHistory = false }
        }
        .sheet(isPresented: $showRecordings) {
            RecordingFilesView(run: model.run, active: model.captureActive)
                .dismissSheetOnOutsideClick { showRecordings = false }
        }
        .sheet(isPresented: $showDeleted) {
            DeletedRecordsView(model: model).dismissSheetOnOutsideClick { showDeleted = false }
        }
        .sheet(item: $editing) { paragraph in
            ParagraphEditor(paragraph: paragraph) { model.editParagraph(paragraph.id, text: $0) }
                .dismissSheetOnOutsideClick { editing = nil }
        }
        .onAppear {
            model.playback.setRecording(model.captureActive)
            model.playback.load(run: model.run, recordID: model.session.id)
            NSApplication.shared.activate(ignoringOtherApps: true); model.updateWindowLevel()
            NSApplication.shared.windows.first?.setFrameAutosaveName("LectureAssistantV2"); model.placeWindowOnMainDisplay()
        }
        .onChange(of: model.session.id) { model.playback.load(run: model.run, recordID: model.session.id) }
        .onChange(of: model.mediaCleanupPaths.contains(model.run.path)) { _, cleaning in if cleaning { showRecordings = false } }
        .alert("기록을 삭제할까요?", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }), presenting: pendingDeletion) { entry in
            Button("취소", role: .cancel) { pendingDeletion = nil }
            Button("삭제", role: .destructive) { pendingDeletion = nil; Task { await model.deleteHistory(entry) } }
        } message: { entry in
            Text("‘\(entry.session.title)’의 전사·요약·녹음 파일을 이 앱의 휴지통으로 보냅니다. 녹음 중인 기록은 먼저 중지합니다.")
        }
    }
    @ViewBuilder
    func livePanels(available: CGFloat, rightWidth: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0*uiScale) {
            HStack {
                TextField("강의 제목", text: $model.session.title).font(.system(size: 20*uiScale, weight: .semibold)).textFieldStyle(.plain).onSubmit { model.persist() }
                Spacer()
                Button { model.copyTranscript() } label: { Label(model.copied ? "복사됨" : "전사 전체 복사", systemImage: model.copied ? "checkmark" : "doc.on.doc") }
                    .labelStyle(.iconOnly).help(model.copied ? "복사됨" : "전사 전체 복사").accessibilityLabel("전사 전체 복사")
                    .disabled(!model.captureActive && model.session.paragraphs.isEmpty && model.partialText.isEmpty)
            }.padding(.bottom, 4*uiScale)
            HStack(spacing: 8*uiScale) {
                Text(RecordDate.label(model.session.createdAt))
                Text("·")
                if model.captureActive {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in Text(timeLabel(model.elapsed)).monospacedDigit() }
                } else { Text(timeLabel(model.elapsed)).monospacedDigit() }
                Text("·"); Text("\(model.session.paragraphs.count)개 문단")
                if model.session.closedAt != nil { Text("기록 완료").foregroundStyle(teal) }
            }.font(.system(size: 11*uiScale)).foregroundStyle(.secondary).lineLimit(1).padding(.bottom, 8*uiScale)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8*uiScale) { recordViewPicker.fixedSize(); Spacer(minLength: 4); contentActions.fixedSize() }
                VStack(alignment: .leading, spacing: 5*uiScale) { recordViewPicker; HStack { Spacer(); contentActions } }
            }.padding(.bottom, 8*uiScale)
            if !model.captureError.isEmpty {
                HStack {
                    Text(model.captureError).textSelection(.enabled)
                    if model.captureError.contains("권한") { Button("설정 열기") { model.openPermissions(speech: model.captureError.contains("음성 인식")) } }
                }.font(.system(size: 12*uiScale)).foregroundStyle(.orange).padding(.bottom, 12*uiScale)
            }
            ContentSearchBar(search: model.contentSearch)
            content
            if model.selectedTab != "transcript" && (model.captureActive || !model.partialText.isEmpty || (model.session.closedAt == nil && !model.session.paragraphs.isEmpty)) {
                Divider().padding(.top, 6*uiScale)
                LiveSpeechPreview(partials: model.partialDisplay, paragraphs: model.session.paragraphs, expanded: $liveTranscriptExpanded)
                    .padding(.top, 5*uiScale)
            }
            if model.importingAudio {
                AudioImportStatusView(progress: model.audioImportProgress, cancel: model.cancelAudioImport)
            }
            AudioPlaybackBar(playback: model.playback, alignment: model.playback.alignment, recording: model.captureActive)
            captureBar
        }.padding(12*uiScale).frame(width: max(340*uiScale, available-rightWidth-9*uiScale), height: height, alignment: .topLeading)
        ColumnResizeDivider { delta in
            let width = min(max(280*uiScale, assistantWidth(in: available)-delta), max(280*uiScale, available-349*uiScale))
            assistantPanelRatio = Double(width / available)
        }.frame(width: 9*uiScale, height: height)
        VStack(spacing: 0*uiScale) {
            HStack(spacing: 8*uiScale) {
                SegmentedTabs(title: "Sonar 패널", tags: ["recommendations", "chat", "notes"], labels: ["추천 질문", "AI 대화", "내 메모"],
                              selection: model.assistantTab) { model.assistantTab = $0 }
                    .equatable().labelsHidden().controlSize(scaledControlSize)
                if model.assistantTab == "recommendations" {
                    if model.session.recommendationHistory.count > model.currentQuestions.count {
                        Button { showPreviousQuestions.toggle() } label: { Image(systemName: showPreviousQuestions ? "clock.fill" : "clock") }
                            .help(showPreviousQuestions ? "현재 추천만 보기" : "이전 추천도 보기")
                            .accessibilityLabel(showPreviousQuestions ? "현재 추천만 보기" : "이전 추천도 보기")
                    }
                    Button { model.requestRecommendations(force: true) } label: { Image(systemName: "arrow.clockwise") }
                        .help("추천 질문 새로 고침").accessibilityLabel("추천 질문 새로 고침")
                        .disabled(model.questionBusy || model.session.paragraphs.isEmpty)
                } else if model.assistantTab == "notes" {
                    if !model.personalNotesFloating {
                        PersonalNotesActions(model: model)
                    }
                    Button { Task { await model.detachPersonalNotes() } } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                    }.disabled(model.movingPersonalNotes)
                        .help(model.personalNotesFloating ? "메모 창 앞으로" : "메모를 별도 창으로 띄우기")
                        .accessibilityLabel(model.personalNotesFloating ? "메모 창 앞으로" : "메모를 별도 창으로 띄우기")
                }
            }.buttonStyle(.borderless).padding(.horizontal, 12*uiScale).padding(.top, 12*uiScale).padding(.bottom, 8*uiScale)
            if model.assistantTab == "recommendations" { recommendations.frame(maxHeight: .infinity) }
            else if model.assistantTab == "notes" {
                if model.personalNotesFloating {
                    VStack(spacing: 12*uiScale) {
                        Image(systemName: "macwindow").font(.system(size: 24*uiScale)).foregroundStyle(teal)
                        Text("메모를 별도 창에서 보고 있습니다.").font(.system(size: 12*uiScale)).foregroundStyle(.secondary)
                        Button("메모 창 앞으로") { model.personalNotesWindow.show() }
                        Button("앱 안에서 보기") { Task { await model.dockPersonalNotes() } }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { PersonalNotesSection(model: model).equatable() }
            }
            else { conversation }
        }.frame(width: rightWidth, height: height).background(.white.opacity(0.6))
    }

    func previewPane(_ session: LectureSession) -> some View {
        let firstTab = !session.document.isEmpty ? "document" :
            (!session.recordMarkdown.isEmpty ? "record" : "transcript")
        return VStack(spacing: 0) {
            LinkedRecordView(session: session, tab: firstTab, inline: true)
                .id(session.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: "waveform").foregroundStyle(.red)
                    Text("녹음 중 · " + model.session.title).lineLimit(1)
                    Spacer()
                    Button("녹음으로 돌아가기") { model.returnToRecording() }
                }.font(.system(size: 12*uiScale, weight: .semibold))
                captureBar
            }.padding(12*uiScale).background(.white.opacity(0.6))
        }
    }

    var header: some View {
        HStack(spacing: 12*uiScale) {
            Button { sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }.help("기록 사이드바 표시 또는 숨기기")
            Button { Task { await model.newSession() } } label: { Label("새 기록", systemImage: "square.and.pencil") }
                .disabled(!model.canCreateSession).help(RecordingShortcut.newRecord.hint())
            Button { model.showAudioImporter = true } label: { Label("음성 가져오기", systemImage: "square.and.arrow.down") }
                .disabled(model.captureActive || !model.canCreateSession).help("음성 파일을 새 기록으로 가져오기 · ⌘O")
            Spacer()
            if model.previewEntry == nil {
                RecordLinkCopyButton(session: model.session, tab: model.selectedTab, feedback: model.copyFeedback)
                if !model.mediaCleanupPaths.contains(model.run.path) && (model.playback.hasAudio || model.captureActive) {
                    Button { showRecordings = true } label: { Image(systemName: "waveform") }.help("녹음본").accessibilityLabel("녹음본")
                }
                Button { model.revealRun() } label: { Image(systemName: "folder") }.help("기록 폴더").accessibilityLabel("기록 폴더")
            }
            Button { model.evenG2.show(model) } label: {
                Label("Even G2", systemImage: "eyeglasses").fixedSize()
            }.help("Even G2 연결 QR 열기").accessibilityLabel("Even G2 연결")
            Toggle(isOn: $model.alwaysOnTop) {
                Image(systemName: model.alwaysOnTop ? "pin.fill" : "pin")
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(model.alwaysOnTop ? Color.red : Color.gray)
            }.toggleStyle(.button).help("항상 위에").accessibilityLabel("항상 위에")
                .onChange(of: model.alwaysOnTop) { model.updateWindowLevel() }
            Button { model.refreshDevices(); model.showSettings = true } label: { Image(systemName: "gearshape") }
                .help("모니터 · 마이크 · AI 연결").accessibilityLabel("설정").disabled(!model.canCreateSession)
        }.buttonStyle(.borderless).controlSize(scaledControlSize).padding(.horizontal, 12*uiScale).frame(height: 32*uiScale)
    }
    var recordViewPicker: some View {
        SegmentedTabs(title: "보기", tags: ["record", "summary", "transcript", "document"], labels: ["실시간 기록", "누적 요약", "전체 전사", "최종 문서"],
                      selection: model.selectedTab) { model.selectedTab = $0 }
            .equatable().labelsHidden().controlSize(scaledControlSize)
    }
    var contentActions: some View {
        HStack(spacing: 6*uiScale) {
            if model.noteEditing && model.noteEditTarget == model.selectedTab {
                Button("취소") { model.cancelNoteEdit() }
                Button("저장") { Task { await model.finishNoteEdit() } }.keyboardShortcut("s", modifiers: .command)
            } else if model.selectedTab == "record" {
                Button { model.copy(model.recordMarkdown) } label: { Image(systemName: "doc.on.doc") }
                    .help("마크다운 복사").accessibilityLabel("마크다운 복사").disabled(model.recordMarkdown.isEmpty)
                Button("편집") { model.beginNoteEdit() }
            } else if model.selectedTab == "summary" {
                Button { model.copy(model.session.cumulativeMarkdown) } label: { Image(systemName: "doc.on.doc") }.help("누적 요약 복사").accessibilityLabel("누적 요약 복사")
                Button { model.requestAnalysis(force: true) } label: { Image(systemName: "arrow.clockwise") }
                    .help("누적 요약 새로 고침").accessibilityLabel("누적 요약 새로 고침").disabled(model.analysisBusy || model.session.paragraphs.isEmpty)
            } else if model.selectedTab == "document" {
                PostDocumentHookButton(model: model)
                if model.documentBusy || model.documentAfterAnalysis { ProgressView().controlSize(.mini) }
                Button { Task { await model.requestDocument() } } label: { Image(systemName: "arrow.clockwise") }
                    .help(model.session.document.isEmpty ? "문서 만들기" : "다시 정리").accessibilityLabel(model.session.document.isEmpty ? "문서 만들기" : "다시 정리")
                    .disabled(model.documentBusy || model.documentAfterAnalysis || model.session.paragraphs.isEmpty)
                Button { model.copyDocument() } label: { Image(systemName: "doc.on.doc") }.help("최종 문서 복사").accessibilityLabel("최종 문서 복사").disabled(model.session.document.isEmpty)
                Button("편집") { model.beginNoteEdit(target: "document") }.disabled(model.session.document.isEmpty || model.documentBusy)
            } else {
                Toggle("따라가기", isOn: $model.followTranscript).toggleStyle(.checkbox).help("새 발언 따라가기")
            }
        }.font(.system(size: 11*uiScale)).controlSize(scaledControlSize).buttonStyle(.borderless)
    }
    @ViewBuilder var content: some View {
        if model.selectedTab == "record" { markdownRecord }
        else if model.selectedTab == "document" {
            VStack(alignment: .leading, spacing: 0*uiScale) {
                if let stage = model.documentStages[model.run.path] {
                    Text(stage).font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
                } else if let review = model.session.documentNoteReview, !model.noteEditing,
                          model.session.documentGenerationState == "complete" {
                    DisclosureGroup("작성 당시 " + review.summary) {
                        ScrollView {
                            Text(review.details).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 150)
                    }.font(.caption).padding(.vertical, 4)
                }
                if model.noteEditing && model.noteEditTarget == "document" {
                    RichTextEditor(text: $model.noteDraft, bridge: model.editorBridge, search: model.contentSearch).id(model.session.id+"-edit-document").frame(maxWidth: .infinity, maxHeight: .infinity)
                        .help("문장을 클릭해 수정하세요. 서식 버튼이나 / 메뉴로 제목·목록·표를 바꿀 수 있습니다.")
                } else if model.session.document.isEmpty {
                    emptyState("doc.text", model.documentBusy ? "전체 강의를 정리하고 있습니다 · 다른 기록을 봐도 계속됩니다" : (model.session.documentGenerationError == nil ? "문서 만들기를 누르면 실행 가이드로 정리합니다" : "최종 문서를 만들지 못했습니다"), model.session.documentGenerationError ?? "전사·누적 요약·내 메모를 참고합니다. 긴 강의는 몇 분 걸릴 수 있습니다.").frame(maxHeight: .infinity, alignment: .top)
                } else { MarkdownPane(markdown: model.finalDocumentMarkdown, documentID: model.session.id+"-document", playback: model.playback, sync: model.audioSyncContext("document"), notionHeadings: true, search: model.contentSearch).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }.frame(maxHeight: .infinity)
        } else if model.selectedTab == "summary" {
            MarkdownPane(markdown: model.session.cumulativeMarkdown, documentID: model.session.id+"-cumulative", playback: model.playback, sync: model.audioSyncContext("summary"), search: model.contentSearch).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else { transcriptContent }
    }
    var markdownRecord: some View {
        VStack(alignment: .leading, spacing: 6*uiScale) {
            if model.noteEditing && model.noteEditTarget == "record" {
                RichTextEditor(text: $model.noteDraft, bridge: model.editorBridge, search: model.contentSearch).id(model.session.id+"-edit-record").frame(maxWidth: .infinity, maxHeight: .infinity)
                    .help("문장을 클릭해 수정하세요. 편집 중 새 요약은 저장할 때 아래에 이어집니다.")
            } else {
                if model.recordMarkdown.isEmpty {
                    emptyState("doc.richtext", "강의가 깔끔한 요약으로 쌓입니다", "확정된 발언을 요약하면 이 문서에 표시됩니다. 편집을 눌러 직접 메모할 수도 있습니다.").frame(maxHeight: .infinity, alignment: .top)
                } else {
                    MarkdownPane(markdown: model.recordMarkdown, documentID: model.session.id+"-record", playback: model.playback, sync: model.audioSyncContext("record"), search: model.contentSearch).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.frame(maxHeight: .infinity)
    }
    var liveTranscriptText: String {
        // A summarized paragraph is still the latest speech. Keep it visible
        // until newer speech arrives, rather than emptying the preview on AI updates.
        let committed = model.session.paragraphs.suffix(2).map { String($0.effectiveText.suffix(2400)) }
        return (committed + [String(model.partialText.suffix(2400))])
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
    }
    var filteredHistory: [HistoryEntry] {
        model.history.filter { entry in
            if model.captureActive && entry.session.id == model.session.id { return false }
            return historySearch.isEmpty || entry.session.title.localizedCaseInsensitiveContains(historySearch)
        }
    }
    var pinnedRecording: some View {
        Button { model.returnToRecording() } label: {
            VStack(alignment: .leading, spacing: 6*uiScale) {
                HStack(spacing: 5*uiScale) {
                    Circle().fill(.red).frame(width: 7*uiScale, height: 7*uiScale)
                    Text("녹음 중").fontWeight(.semibold)
                    Spacer(minLength: 0)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(timeLabel(model.elapsed)).monospacedDigit()
                    }
                }.font(.system(size: 11*uiScale)).foregroundStyle(teal)
                Text(model.session.title).font(.system(size: 12*uiScale, weight: .semibold)).lineLimit(2)
            }.padding(10*uiScale).frame(maxWidth: .infinity, alignment: .leading)
                .background(teal.opacity(0.09), in: RoundedRectangle(cornerRadius: 9*uiScale))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help("현재 녹음으로 돌아가기")
        .contextMenu { Button("기록 링크 복사") { model.copyRecordLink(model.session) } }
    }
    var sidebar: some View {
        VStack(alignment: .leading, spacing: 10*uiScale) {
            HStack { Text("모든 기록").font(.system(size: 14*uiScale, weight: .semibold)); Spacer(); Text("\(model.history.count)").font(.system(size: 12*uiScale)).foregroundStyle(.secondary) }
            if model.captureActive { pinnedRecording }
            TextField("기록 검색", text: $historySearch).textFieldStyle(.roundedBorder).font(.system(size: 12*uiScale))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5*uiScale) {
                    ForEach(filteredHistory) { entry in
                        let selected = entry.session.id == (model.previewID ?? model.session.id)
                        HStack(alignment: .top, spacing: 0*uiScale) {
                        Button { Task { await model.selectHistory(entry) } } label: {
                            VStack(alignment: .leading, spacing: 6*uiScale) {
                                HStack(alignment: .top, spacing: 6*uiScale) {
                                    Image(systemName: "doc.text").font(.system(size: 11*uiScale)).foregroundStyle(selected ? teal : .secondary).padding(.top, 3*uiScale)
                                    Text(entry.session.title).font(.system(size: 12*uiScale, weight: selected ? .semibold : .medium)).lineLimit(2).multilineTextAlignment(.leading)
                                }
                                Text(RecordDate.label(entry.session.createdAt)).font(.system(size: 10*uiScale)).foregroundStyle(.secondary)
                                Text("\(timeLabel(entry.session.elapsed)) · \(entry.session.paragraphs.count)개 문단").font(.system(size: 10*uiScale)).foregroundStyle(selected ? teal : .secondary)
                            }.padding(11*uiScale).frame(maxWidth: .infinity, alignment: .leading)
                                .background(selected ? teal.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 9*uiScale))
                                // A plain button only hit-tests drawn pixels; make the whole row clickable.
                                .contentShape(RoundedRectangle(cornerRadius: 9*uiScale))
                        }.buttonStyle(.plain).disabled(model.captureBusy)
                        Button(role: .destructive) { pendingDeletion = entry } label: { Image(systemName: "trash").font(.system(size: 11*uiScale)).padding(.top, 13*uiScale).padding(.trailing, 6*uiScale) }
                            .buttonStyle(.borderless).help("기록 삭제").accessibilityLabel(entry.session.title+" 기록 삭제").disabled(model.captureBusy)
                        }
                        .contextMenu {
                            Button("기록 링크 복사") { model.copyRecordLink(entry.session) }
                            Button("기록 삭제", role: .destructive) { pendingDeletion = entry }.disabled(model.captureBusy)
                        }
                    }
                    if filteredHistory.isEmpty { Text("검색한 기록이 없습니다.").font(.system(size: 12*uiScale)).foregroundStyle(.secondary).padding(.top, 20*uiScale) }
                }
            }
            Button { model.loadDeletedHistory(); showDeleted = true } label: { Label("휴지통", systemImage: "trash") }.buttonStyle(.borderless).font(.system(size: 11*uiScale))
        }.padding(12*uiScale).background(Color.white.opacity(0.42))
    }
    var transcriptContent: some View {
        VStack(alignment: .leading, spacing: 0*uiScale) {
            SpeechTranscriptPane(partials: model.partialDisplay, paragraphs: model.session.paragraphs,
                           summaries: model.selectedTab == "record", follow: model.followTranscript,
                           emptyText: model.captureActive ? "듣고 있습니다. 말소리가 감지되면 전사가 나타납니다." : "강의 기록을 시작하세요. 기본 입력은 맥북 마이크와 컴퓨터 소리입니다.",
                           onEdit: { editing = $0 }, search: model.contentSearch)
                .background(ScrollIntentObserver { model.followTranscript = false })
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        }
    }
    var captureStateLabel: String {
        if model.importingAudio { return "음성 가져오는 중" }
        if model.captureBusy { return "연결 중" }
        if model.captureActive { return model.captureStatus }
        if model.session.closedAt != nil { return "기록 완료" }
        return model.session.elapsed > 0 ? "일시정지" : "녹음 대기"
    }
    var captureBar: some View {
        VStack(spacing: 6*uiScale) {
            if model.analysisBusy { HStack(spacing: 6*uiScale) { ProgressView().controlSize(.mini); Text(model.analysisStatus).font(.system(size: 10*uiScale)).lineLimit(1); Spacer() }.foregroundStyle(.secondary) }
            if !model.aiError.isEmpty {
                HStack { Text(model.aiError).font(.system(size: 11*uiScale)).foregroundStyle(.orange).lineLimit(3); Spacer(); Button("다시 시도") { if model.selectedTab == "document" { Task { await model.requestDocument() } } else { model.requestAnalysis(force: true) } } }
            }
            HStack(spacing: 8*uiScale) {
                Circle().fill(model.captureActive ? teal : Color.gray.opacity(0.4)).frame(width: 6*uiScale, height: 6*uiScale)
                Text(captureStateLabel).font(.system(size: 11*uiScale)).lineLimit(1).layoutPriority(-1).help(model.captureStatus)
                if model.captureActive { CaptureMeterView(meter: model.captureMeter).frame(width: 42*uiScale) }
                Spacer(minLength: 0)
                Button { Task { await model.toggleMicrophone() } } label: {
                    Image(systemName: model.microphoneMuted || model.selectedMicrophone == "none" ? "mic.slash.fill" : "mic.fill")
                        .foregroundStyle(model.microphoneMuted || model.selectedMicrophone == "none" ? Color.red : teal).padding(3*uiScale)
                }.buttonStyle(.borderless).disabled(!model.canToggleMicrophone)
                    .help(model.selectedMicrophone == "none" ? "설정에서 마이크를 선택하세요 · ⌘⇧M" : RecordingShortcut.microphone.hint(model.microphoneMuted ? "마이크 켜기" : "마이크 끄기"))
                    .accessibilityLabel(model.microphoneMuted || model.selectedMicrophone == "none" ? "마이크 켜기" : "마이크 끄기")
                Button { Task { await model.toggleSystemAudio() } } label: {
                    Image(systemName: model.systemAudio ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .foregroundStyle(model.systemAudio ? teal : Color.red).padding(3*uiScale)
                }.buttonStyle(.borderless).disabled(!model.canToggleCaptureInputs)
                    .help(model.systemAudioAction).accessibilityLabel(model.systemAudioAction)
                Button { Task { await model.toggleScreenCapture() } } label: {
                    Image(systemName: "display")
                        .overlay { if !model.screenCaptureEnabled { Image(systemName: "line.diagonal") } }
                        .foregroundStyle(model.screenCaptureEnabled ? teal : Color.red).padding(3*uiScale)
                }.buttonStyle(.borderless).disabled(!model.canToggleCaptureInputs)
                    .accessibilityLabel(model.screenCaptureAction)
                    .background(ScreenHoverPreview(target: model.displays.first(where: { $0.id == model.selectedDisplay }).map {
                        ScreenPreviewTarget(displayID: $0.displayID, label: $0.label, width: $0.width, height: $0.height)
                    }, captureEnabled: model.screenCaptureEnabled, captureActive: model.captureActive, scale: uiScale))
                    .contextMenu { Button("화면 문맥 보기") { showScreenContext = true } }
                    .popover(isPresented: $showScreenContext, arrowEdge: .top) { screenContextView }
                if (model.captureActive || model.session.elapsed > 0) && model.session.closedAt == nil {
                    Button("종료") { Task { await model.finishRecording() } }.disabled(!model.canFinishRecording)
                        .help(RecordingShortcut.finish.hint()).accessibilityLabel("기록 종료")
                }
                Button { Task { await model.toggleCapture() } } label: {
                    Label(model.importingAudio ? "가져오는 중" : model.captureBusy ? "연결 중" : model.captureActive ? "잠시 멈춤" : "시작", systemImage: model.captureActive ? "pause.fill" : "record.circle")
                        .font(.system(size: 12*uiScale, weight: .semibold)).padding(.horizontal, 10*uiScale).padding(.vertical, 5*uiScale).foregroundStyle(.white).background(teal, in: Capsule())
                }.buttonStyle(.plain).disabled(!model.canStartCapture && !model.canPauseCapture)
                    .help(model.captureActive ? RecordingShortcut.pause.hint() : RecordingShortcut.start.hint())
            }.controlSize(scaledControlSize).padding(.horizontal, 10*uiScale).padding(.vertical, 4*uiScale).background(.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 8*uiScale))
        }.padding(.top, 8*uiScale)
    }
    var screenContextView: some View {
        VStack(alignment: .leading, spacing: 10*uiScale) {
            Text(model.screenStatus).font(.system(size: 12*uiScale)).foregroundStyle(.secondary)
            if let image = model.frameImage { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxHeight: 180*uiScale) }
            Text(!model.screenCaptureEnabled ? "화면 캡처 꺼짐 · 소리만 기록" : model.screenSummaries ? "화면+음성 요약 · 화면 근거 \(model.session.visualSummaryCount)개 구간" : "음성 요약 · 화면 문자 미리보기").font(.system(size: 12*uiScale, weight: .semibold))
            if model.screenSummaries, let block = model.session.liveBlocks?.last(where: { !($0.screenFacts ?? []).isEmpty }) {
                Text("\(timeLabel(block.start)) ~ \(timeLabel(block.end)) · " + (block.screenFacts ?? []).joined(separator: " · ")).font(.system(size: 12*uiScale)).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.screenSummaries ? "5초 간격으로 확인한 화면을 같은 시점의 전사와 함께 요약합니다. 변경된 화면 중 구간별 대표 이미지를 사용합니다." : (model.visual?.screen_facts.prefix(5).joined(separator: " · ") ?? "선택한 화면의 글자를 30초 간격으로 읽습니다."))
                    .font(.system(size: 12*uiScale)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16*uiScale).frame(width: 360*uiScale)
    }
    var recommendations: some View {
        VStack(alignment: .leading, spacing: 0*uiScale) {
            QuestionFeedbackLauncher(controller:model.questionFeedback,makeBatch:{model.feedbackBatch()},selection:{model.recommendationModel})
            if model.questionBusy || !model.questionError.isEmpty {
                HStack(spacing: 6*uiScale) {
                    if model.questionBusy { ProgressView().controlSize(.mini) }
                    Text(model.questionError.isEmpty ? model.questionStatus : model.questionError).font(.system(size: 10*uiScale)).foregroundStyle(.secondary)
                }.padding(.horizontal,12*uiScale).padding(.bottom,6*uiScale)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8*uiScale) {
                    if model.currentQuestions.isEmpty && !showPreviousQuestions { Text("강의의 근거와 한계를 짚는 질문을 제안합니다. 좋은 질문이 없으면 억지로 채우지 않습니다.").font(.system(size: 15*uiScale)).foregroundStyle(.secondary).padding(.vertical, 20*uiScale) }
                    ForEach(model.session.recommendations(contextKey:model.questionContextKey,includePrevious:showPreviousQuestions).sorted { ($0.number ?? 0) > ($1.number ?? 0) }) { question in
                        HStack(alignment: .top, spacing: 9*uiScale) {
                            Toggle("", isOn: Binding(get: { question.asked }, set: { model.setQuestionAsked(question.id, asked: $0) }))
                                .labelsHidden().toggleStyle(.checkbox).padding(.top, 2*uiScale)
                                .accessibilityLabel("\(question.number ?? 0)번 질문 완료")
                            Text("\(question.number ?? 0).")
                                .font(.system(size: 15*uiScale, weight: .semibold, design: .monospaced)).foregroundStyle(teal).padding(.top, 2*uiScale)
                            VStack(alignment: .leading, spacing: 8*uiScale) {
                                Button { model.askQuestion(question.question,recommendationID:question.id); model.assistantTab = "chat" } label: {
                                    VStack(alignment: .leading, spacing: 5*uiScale) {
                                        if question.resolvedAt != nil { Text("강의에서 답변됨").font(.system(size: 9*uiScale)).foregroundStyle(.secondary) }
                                        Text(question.question).font(.system(size: 15*uiScale, weight: .medium))
                                            .foregroundStyle(question.asked ? .secondary : ink)
                                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.plain).disabled(model.chatBusy)
                                if let trigger = QuestionPipeline.trigger(for:question,session:model.session), !trigger.text.isEmpty {
                                    VStack(alignment:.leading,spacing:5*uiScale) {
                                        Text(trigger.excerpts.allSatisfy(\.screen) ? "화면에 나온 내용" : "강의에서 나온 말")
                                            .font(.system(size:15*uiScale,weight:.medium)).foregroundStyle(teal)
                                        Text(trigger.text).font(.system(size:15*uiScale)).multilineTextAlignment(.leading)
                                            .fixedSize(horizontal:false,vertical:true)
                                    }.padding(8*uiScale).frame(maxWidth:.infinity,alignment:.leading)
                                        .background(teal.opacity(0.04),in:RoundedRectangle(cornerRadius:6*uiScale))
                                }
                                let sessionID = model.session.id
                                TextEditor(text: Binding(
                                    get: { model.session.questions.first(where: { $0.id == question.id })?.answer ?? "" },
                                    set: { model.setQuestionAnswer(question.id, answer: $0, sessionID: sessionID) }
                                ))
                                    .font(.system(size: 15*uiScale)).scrollContentBackground(.hidden).frame(height: 76*uiScale)
                                    .overlay(alignment: .topLeading) {
                                        if !question.hasAnswer {
                                            Text("들은 답변을 적어두세요").font(.system(size: 15*uiScale)).foregroundStyle(.tertiary)
                                                .padding(.leading, 5*uiScale).padding(.top, 1*uiScale).allowsHitTesting(false)
                                        }
                                    }
                                    .padding(5*uiScale).background(Color.black.opacity(0.025), in: RoundedRectangle(cornerRadius: 6*uiScale))
                                    .overlay(RoundedRectangle(cornerRadius: 6*uiScale).stroke(Color.black.opacity(0.08)))
                                    .accessibilityLabel("\(question.number ?? 0)번 질문 답변 메모")
                                    .help("이 질문에 대한 답변을 직접 적으면 기록에 자동 저장됩니다.")
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(11*uiScale).frame(maxWidth: .infinity, alignment: .leading)
                            .background(question.asked ? teal.opacity(0.04) : Color.white, in: RoundedRectangle(cornerRadius: 9*uiScale))
                    }
                }
            }
        }.padding(.horizontal, 12*uiScale).padding(.bottom, 12*uiScale)
    }
    var conversation: some View {
        VStack(alignment: .leading, spacing: 8*uiScale) {
            ChatPane(messages: model.session.messages) { model.copy($0) }
                .id(model.session.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 8*uiScale) {
                TextField("강의 내용부터 새로운 주제까지 물어보세요", text: $model.questionText, axis: .vertical).textFieldStyle(.plain).lineLimit(1...4).font(.system(size: 15*uiScale))
                    .frame(minHeight: 28*uiScale, alignment: .topLeading)
                HStack(spacing: 10*uiScale) {
                    AIChatModelMenu(connections: model.connections,
                        provider: Binding(get: { model.chatModelSelection.provider }, set: { model.selectChatProvider($0) }),
                        selection: Binding(get: { model.chatModelSelection.model }, set: { model.selectChatModel($0) }))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    if model.chatBusy {
                        Button { model.cancelQuestion() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 25*uiScale)).foregroundStyle(teal) }
                            .help("응답 취소").accessibilityLabel("응답 취소")
                    } else {
                        Button { model.askQuestion() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 25*uiScale)).foregroundStyle(teal) }
                            .keyboardShortcut(.return, modifiers: .command).disabled(model.questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .help("질문 보내기 · ⌘Enter").accessibilityLabel("질문 보내기")
                    }
                }.buttonStyle(.plain)
            }.padding(10*uiScale).background(.white, in: RoundedRectangle(cornerRadius: 14*uiScale)).overlay(RoundedRectangle(cornerRadius: 14*uiScale).stroke(Color.black.opacity(0.09)))
        }.padding(.horizontal, 12*uiScale).padding(.bottom, 12*uiScale)
    }
    func emptyState(_ icon: String, _ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 10*uiScale) {
            Image(systemName: icon).font(.system(size: 25*uiScale)).foregroundStyle(teal.opacity(0.6)).padding(.bottom, 6*uiScale)
            Text(title).font(.system(size: 17*uiScale, weight: .medium))
            Text(subtitle).font(.system(size: 12*uiScale)).foregroundStyle(.secondary).lineSpacing(4*uiScale)
        }.padding(.vertical, 36*uiScale).frame(maxWidth: .infinity, alignment: .leading)
    }
    var historySheet: some View {
        VStack(alignment: .leading, spacing: 16*uiScale) {
            HStack { Text("강의 기록").font(.system(size: 22*uiScale, weight: .bold)); Spacer(); Button("닫기") { model.showHistory = false } }
            List(model.history) { entry in
                Button { Task { await model.selectHistory(entry) } } label: {
                    VStack(alignment: .leading, spacing: 5*uiScale) {
                        Text(entry.session.title).font(.system(size: 13*uiScale, weight: .semibold))
                        Text("\(RecordDate.label(entry.session.createdAt)) · \(entry.session.paragraphs.count)개 문단 · \(timeLabel(entry.session.elapsed))")
                            .font(.system(size: 12*uiScale)).foregroundStyle(.secondary)
                    }.padding(.vertical, 6*uiScale).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
            }
            Text("이전 버전 기록은 기록 폴더에 그대로 보존되어 있습니다.").font(.system(size: 12*uiScale)).foregroundStyle(.secondary)
        }.padding(24*uiScale).frame(width: 600*uiScale, height: 420*uiScale)
    }
}

// On macOS 26 every re-evaluation of a SwiftUI segmented Picker leaves 2-3 dead
// records in SwiftUI's ObservationCenter. Each later layout walks all of them, so
// after a long recording a resize or divider drag took ~0.6-1.3s. Use with
// .equatable() so the picker is rebuilt only when its selection or labels change.
struct SegmentedTabs: View, Equatable {
    let title: String
    let tags: [String]
    let labels: [String]
    let selection: String
    let select: (String) -> Void
    static func == (a: SegmentedTabs, b: SegmentedTabs) -> Bool {
        a.title == b.title && a.tags == b.tags && a.labels == b.labels && a.selection == b.selection
    }
    var body: some View {
        Picker(title, selection: Binding(get: { selection }, set: select)) {
            ForEach(Array(zip(tags, labels)), id: \.0) { Text($0.1).tag($0.0) }
        }.pickerStyle(.segmented)
    }
}

struct ColumnResizeDivider: NSViewRepresentable {
    var help = "좌우로 드래그해 기록과 AI 대화 영역의 비율을 조절합니다"
    var label = "기록과 AI 대화 영역 너비 조절"
    let onDrag: (CGFloat) -> Void
    func makeNSView(context: Context) -> Handle {
        let view = Handle(); view.onDrag = onDrag
        view.toolTip = help
        view.setAccessibilityElement(true); view.setAccessibilityRole(.splitter)
        view.setAccessibilityLabel(label)
        return view
    }
    func updateNSView(_ view: Handle, context: Context) { view.onDrag = onDrag }
    final class Handle: NSView {
        var onDrag: ((CGFloat) -> Void)?
        var previousX: CGFloat?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.midX-0.5, y: 0, width: 1, height: bounds.height).fill()
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX-1.5, y: bounds.midY-18, width: 3, height: 36), xRadius: 1.5, yRadius: 1.5).fill()
        }
        override func mouseDown(with event: NSEvent) { previousX = event.locationInWindow.x }
        override func mouseDragged(with event: NSEvent) {
            let current = event.locationInWindow.x
            if let previousX { onDrag?(current-previousX) }
            previousX = current
        }
        override func mouseUp(with event: NSEvent) { previousX = nil }
    }
}

struct ParagraphEditor: View {
    let paragraph: Paragraph
    let save: (String) -> Void
    @Environment(\.dismiss) var dismiss
    @State var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("전사 수정 · " + timeLabel(paragraph.start)).font(.title2.bold())
            Text("원래 인식 결과는 보존하고 수정한 내용을 복사·요약·질문에 반영합니다.").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.system(size: 15)).frame(minHeight: 220)
            HStack { Spacer(); Button("취소") { dismiss() }; Button("저장") { save(text); dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 620).onAppear { text = paragraph.effectiveText }
    }
}
struct ScrollIntentObserver: NSViewRepresentable {
    let onScroll: () -> Void
    func makeNSView(context: Context) -> ObserverView { let view = ObserverView(); view.onScroll = onScroll; return view }
    func updateNSView(_ view: ObserverView, context: Context) { view.onScroll = onScroll }
    final class ObserverView: NSView {
        var onScroll: (() -> Void)?
        var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                if let self, event.window == self.window, event.scrollingDeltaY > 0,
                   self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { self.onScroll?() }
                return event
            }
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
