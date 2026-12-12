import SwiftUI
import AppKit

struct QuestionFeedbackLauncher: View {
    @ObservedObject var controller: QuestionFeedbackController
    let makeBatch: () -> QuestionFeedbackBatch
    let selection: () -> AIModelSelection
    @State private var show = false
    @State private var tab = "review"
    @Environment(\.lectureUIScale) private var scale
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Button {
                    if controller.state.draft == nil { controller.begin(makeBatch()) }; tab = "review"; show = true
                } label: { Label("질문 평가",systemImage:"hand.thumbsup") }
                    .disabled(!controller.loaded).accessibilityLabel("추천 질문 평가")
                Button("직접 입력") {
                    if (controller.state.manualPreferences ?? []).isEmpty {let b=makeBatch();controller.beginManual(recordID:b.recordID,title:b.title)}
                    tab="manual";show=true
                }
                    .disabled(!controller.loaded).accessibilityLabel("추천 질문 기준 직접 입력")
                Spacer(minLength:0)
                Button("학습 기록") { tab = "history"; show = true }.buttonStyle(.borderless)
            }
            if controller.analyzing {
                HStack(spacing:5) { ProgressView().controlSize(.mini); Text("선택한 질문의 특징 분석 중") }.foregroundStyle(.secondary)
            } else if !controller.storageError.isEmpty {
                Text(controller.storageError).foregroundStyle(.orange).lineLimit(2)
            } else if let v = controller.state.activeVersion {
                Text(controller.state.enabled ? "내 평가 반영 중 · 버전 \(v.number)" : "내 평가 참고 꺼짐").foregroundStyle(.secondary)
            }
        }.font(.system(size:11*scale)).padding(.bottom,8*scale)
            .sheet(isPresented:$show) {
                QuestionFeedbackSheet(controller:controller,makeBatch:makeBatch,selection:selection,tab:$tab)
                    .dismissSheetOnOutsideClick { controller.saveNow(); show = false }
            }
    }
}
struct QuestionFeedbackSheet: View {
    @ObservedObject var controller: QuestionFeedbackController
    let makeBatch: () -> QuestionFeedbackBatch
    let selection: () -> AIModelSelection
    @Binding var tab: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.lectureUIScale) private var scale
    @State private var confirmDiscard = false
    @State private var confirmReset = false
    @State private var manualDeleteID:String?
    var size: CGSize { NSScreen.main?.visibleFrame.size ?? CGSize(width:1200,height:900) }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(tab == "manual" ? "질문 기준 직접 입력":"질문 평가").font(.system(size:20*scale,weight:.bold)); Spacer()
                Button("닫기") { controller.saveNow(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            SegmentedTabs(title:"질문 평가 화면",tags:["review","manual","history"],labels:["질문 평가","직접 입력","학습 기록"],selection:tab) { tab = $0 }.equatable()
            if !controller.storageError.isEmpty {
                HStack { Text(controller.storageError).foregroundStyle(.orange); Button("저장 재시도") { controller.saveNow() } }
            }
            if !controller.status.isEmpty { Text(controller.status).font(.system(size:12*scale)).foregroundStyle(.secondary) }
            if tab == "review" { review } else if tab == "manual" { manual } else { history }
        }.font(.system(size:15*scale)).padding(20)
            .frame(width:min(760,size.width-100),height:min(780,size.height-100))
            .alert("작성 중인 평가를 버릴까요?",isPresented:$confirmDiscard) {
                Button("돌아가기",role:.cancel) {}; Button("평가 초안 버리기",role:.destructive) { controller.discardDraft() }
            } message: { Text("이미 반영한 평가와 강의 기록은 그대로 남습니다.") }
            .alert("선호 기준을 초기화할까요?",isPresented:$confirmReset) {
                Button("돌아가기",role:.cancel) {}; Button("초기화") { controller.reset() }
            } message: { Text("평가와 직접 입력한 기준·예시는 이전 버전에 남으며 되돌릴 수 있습니다.") }
            .alert("직접 입력한 항목을 삭제할까요?",isPresented:Binding(get:{manualDeleteID != nil},set:{if !$0 {manualDeleteID=nil}})) {
                Button("돌아가기",role:.cancel) {manualDeleteID=nil}
                Button("삭제",role:.destructive) {if let id=manualDeleteID {controller.removeManual(id)};manualDeleteID=nil}
            } message: {Text("다음 질문부터 참고하지 않습니다. 이전 버전에는 이력이 남습니다.")}
    }
    @ViewBuilder var review: some View {
        if let draft = controller.state.draft {
            Text(draft.title).fontWeight(.semibold).lineLimit(2)
            Text("좋은 질문만 체크하세요. \(draft.items.count)개로 고정된 목록이며 새 질문은 다음 평가에 들어갑니다.")
                .font(.system(size:12*scale)).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:14) { ForEach(draft.items) { feedbackRow($0) } }.padding(.trailing,8)
            }
            Toggle("목록 전체를 검토했어요 · 선택하지 않은 질문은 이번에는 제외",isOn:Binding(
                get:{controller.state.draft?.allReviewed ?? false},set:{controller.setAllReviewed($0)}))
                .font(.system(size:12*scale)).accessibilityLabel("질문 목록 전체 검토 완료")
            Text("체크하지 않으면 미평가로 남습니다. 반영 시 질문과 짧은 강의 근거를 추천 질문에 설정한 AI로 보냅니다. 개인 메모와 답변 메모는 보내지 않습니다.")
                .font(.system(size:11*scale)).foregroundStyle(.secondary)
            HStack {
                Button("초안 버리기") { confirmDiscard = true }; Spacer()
                Text("좋음 \(draft.items.filter{$0.rating == .liked}.count)개").foregroundStyle(.secondary)
                Button("평가 반영") { if controller.submit(selection:selection()) != nil { tab = "history" } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.allReviewed && !draft.items.contains(where:{$0.rating != .unrated || $0.reason != .none}))
                    .accessibilityLabel("추천 질문 평가 반영")
            }
        } else {
            VStack(spacing:14) {
                Image(systemName:"hand.thumbsup").font(.largeTitle).foregroundStyle(teal)
                Text("좋은 질문을 고르면 다음 추천에 반영합니다.")
                Button("현재 기록의 질문 평가하기") { controller.begin(makeBatch()) }.disabled(!controller.loaded)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }
    func feedbackRow(_ item:QuestionFeedbackItem) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Toggle(isOn:Binding(get:{ item.rating == .liked },set:{ value in
                controller.editItem(item.id) { $0.rating = value ? .liked:.unrated; if value { $0.reason = .none } }
            })) { Text("\(item.number ?? 0). "+item.question).fixedSize(horizontal:false,vertical:true) }
                .toggleStyle(.checkbox).accessibilityLabel("\(item.number ?? 0)번 좋은 질문")
            if !item.heard.isEmpty { Text("강의에서 나온 말 · "+item.heard).font(.system(size:12*scale)).foregroundStyle(.secondary) }
            if item.rating != .liked {
                HStack {
                    Button(item.rating == .excluded ? "제외 취소" : "이번에는 제외") {
                        controller.editItem(item.id) { $0.rating = $0.rating == .excluded ? .unrated:.excluded; if $0.rating == .unrated { $0.reason = .none } }
                    }.font(.system(size:12*scale))
                    Picker("제외 이유",selection:Binding(get:{item.reason},set:{ value in
                        controller.editItem(item.id) { $0.reason = value; if value != .none { $0.rating = .excluded } }
                    })) { ForEach(QuestionFeedbackReason.allCases) { Text($0.title).tag($0) } }.labelsHidden()
                }
                Text(item.rating == .excluded ? "이번에는 제외 · 이유가 없으면 약하게만 참고합니다" : "아직 미평가")
                    .font(.system(size:11*scale)).foregroundStyle(.secondary)
            }
            DisclosureGroup("내가 원하는 질문으로 고치기 (선택 사항)") {
                TextField("어떻게 물으면 좋을까요?",text:Binding(get:{item.editedQuestion},set:{ value in
                    controller.editItem(item.id) { $0.editedQuestion = String(value.prefix(160)) }
                }),axis:.vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
            }.font(.system(size:12*scale))
            DisclosureGroup("평가 이유 직접 적기 (선택 사항)") {
                TextField("좋거나 별로였던 이유를 자유롭게 적어주세요",text:Binding(get:{item.userComment ?? ""},set:{value in
                    controller.editItem(item.id) {$0.userComment=String(value.prefix(500))}
                }),axis:.vertical).textFieldStyle(.roundedBorder).lineLimit(2...5)
                    .accessibilityLabel("\(item.number ?? 0)번 질문 평가 이유 직접 입력")
                Text("좋음 또는 제외를 선택한 뒤 평가 반영을 누르면 함께 저장됩니다.").foregroundStyle(.secondary)
            }.font(.system(size:12*scale))
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
            .background(item.rating == .liked ? teal.opacity(0.06):Color.black.opacity(0.025),in:RoundedRectangle(cornerRadius:8))
    }
    var manual: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                Text("원하는 기준이나 질문 예시를 직접 적으면 AI 분석을 기다리지 않고 다음 질문 생성·심사에 참고합니다.")
                    .font(.system(size:12*scale)).foregroundStyle(.secondary)
                if !controller.manualError.isEmpty {Text(controller.manualError).foregroundStyle(.orange)}
                if let draft=controller.state.manualDraft {
                    SegmentedTabs(title:"입력 종류",tags:QuestionManualKind.allCases.map(\.rawValue),labels:QuestionManualKind.allCases.map(\.title),selection:draft.kind.rawValue) { value in
                        if let kind=QuestionManualKind(rawValue:value) { controller.editManualDraft{$0.kind=kind} }
                    }.equatable()
                    Toggle("모든 기록에 적용",isOn:Binding(get:{draft.allRecords},set:{v in controller.editManualDraft{$0.allRecords=v}}))
                    Toggle("이 항목 사용",isOn:Binding(get:{draft.enabled},set:{v in controller.editManualDraft{$0.enabled=v}}))
                    if !draft.allRecords {Text("적용 기록 · "+(draft.recordTitle ?? "선택한 기록")).font(.system(size:12*scale)).foregroundStyle(.secondary)}
                    Text(draft.kind == .criterion ? "원하는 추천 기준":"질문 예시").fontWeight(.semibold)
                    TextEditor(text:Binding(get:{draft.text},set:{v in controller.editManualDraft{$0.text=String(v.prefix(600))}}))
                        .font(.system(size:15*scale)).frame(height:130*min(scale,1.3))
                        .padding(5).overlay(RoundedRectangle(cornerRadius:6).stroke(Color.secondary.opacity(0.3)))
                        .accessibilityLabel("직접 입력 내용")
                    Text("\(draft.text.count)/600자 · 예: 한 질문에서는 한 가지 의문만 쉽게 물어봐.")
                        .font(.system(size:11*scale)).foregroundStyle(.secondary)
                    TextField("이 기준이나 예시가 중요한 이유 (선택 사항)",text:Binding(get:{draft.reason},set:{v in controller.editManualDraft{$0.reason=String(v.prefix(500))}}),axis:.vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(2...4).accessibilityLabel("직접 입력 이유")
                    if draft.kind != .criterion {
                        TextField("질문이 나온 배경이나 들은 말 (선택 사항)",text:Binding(get:{draft.context},set:{v in controller.editManualDraft{$0.context=String(v.prefix(600))}}),axis:.vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...4).accessibilityLabel("직접 입력 질문 배경")
                    }
                    HStack {
                        Button("입력 취소") {controller.discardManualDraft()};Spacer()
                        Button("저장하고 반영") {_=controller.saveManual()}.buttonStyle(.borderedProminent)
                            .disabled(draft.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            .accessibilityLabel("직접 입력 저장하고 반영")
                    }
                } else {
                    Button("기준·질문 예시 추가") {let b=makeBatch();controller.beginManual(recordID:b.recordID,title:b.title)}
                }
                Text("저장한 직접 입력").fontWeight(.semibold)
                if (controller.state.manualPreferences ?? []).isEmpty {Text("아직 직접 입력한 항목이 없습니다.").foregroundStyle(.secondary)}
                ForEach((controller.state.manualPreferences ?? []).reversed()) {entry in
                    VStack(alignment:.leading,spacing:8) {
                        HStack {
                            Text(entry.kind.title).fontWeight(.semibold);Spacer()
                            Toggle("사용",isOn:Binding(get:{entry.enabled},set:{controller.setManualEnabled(entry.id,$0)})).toggleStyle(.switch).controlSize(.small)
                        }
                        Text(entry.text).fixedSize(horizontal:false,vertical:true)
                        if !entry.reason.isEmpty {Text("내가 적은 이유 · "+entry.reason).font(.system(size:12*scale))}
                        Text("사용자 직접 입력 · "+(entry.allRecords ? "모든 기록":entry.recordTitle ?? "해당 기록"))
                            .font(.system(size:11*scale)).foregroundStyle(.secondary)
                        HStack {
                            Button("수정") {controller.editManual(entry.id)}.disabled(controller.state.manualDraft != nil)
                            Button("삭제") {manualDeleteID=entry.id}
                        }.font(.system(size:12*scale))
                    }.padding(12).background(teal.opacity(0.04),in:RoundedRectangle(cornerRadius:8))
                }
            }.padding(.trailing,8)
        }
    }
    var history: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                Toggle("다음 질문에 내 평가 참고",isOn:Binding(get:{controller.state.enabled},set:{controller.setEnabled($0)}))
                Text("직접 입력 \((controller.state.manualPreferences ?? []).filter{$0.enabled}.count)개 · 평가 반영 \(controller.state.effectiveItems().count)개")
                    .font(.system(size:12*scale)).foregroundStyle(.secondary)
                HStack {
                    if let v = controller.state.activeVersion { Text("사용 중인 선호 · 버전 \(v.number)") } else { Text("아직 반영한 평가가 없습니다") }
                    Spacer(); Button("선호 초기화") { confirmReset = true }.disabled(controller.state.versions.isEmpty)
                }
                if let profile = controller.state.activeVersion, !profile.rules.isEmpty {
                    ForEach(profile.rules) { rule in
                        VStack(alignment:.leading,spacing:4) {
                            Text((rule.direction == "prefer" ? "참고할 특징 · ":"피할 특징 · ")+rule.text)
                            Text("AI 분석 · \(rule.itemIDs.count)개 평가 근거 · "+(rule.scope == "general" ? "여러 기록에서 관찰":"해당 기록에 한정"))
                                .font(.system(size:11*scale)).foregroundStyle(.secondary)
                        }
                    }
                }
                if !controller.state.versions.isEmpty {
                    DisclosureGroup("이전 버전으로 되돌리기") {
                        ForEach(controller.state.versions.reversed()) { version in
                            HStack {
                                Text("버전 \(version.number) · "+version.note).font(.system(size:12*scale)); Spacer()
                                Button(controller.state.activeVersionID == version.id ? "사용 중":"되돌리기") { controller.restore(version.id) }
                                    .disabled(controller.state.activeVersionID == version.id)
                            }
                        }
                    }
                }
                ForEach(controller.state.batches.reversed()) { batch in
                    VStack(alignment:.leading,spacing:8) {
                        HStack {
                            Text(batch.title).fontWeight(.semibold); Spacer()
                            if batch.revokedAt == nil { Button("평가 취소") { controller.revoke(batch.id) } }
                            else { Text("취소됨").foregroundStyle(.secondary) }
                        }
                        Text("좋음 \(batch.items.filter{$0.rating == .liked}.count) · 제외 \(batch.items.filter{$0.rating == .excluded}.count) · 미평가 \(batch.items.filter{$0.rating == .unrated}.count)")
                            .font(.system(size:12*scale)).foregroundStyle(.secondary)
                        if let analysis = batch.analysis { Text(analysis.summary) }
                        else if batch.revokedAt == nil {
                            HStack {
                                Text(batch.analysisError == nil ? "선택 사례는 저장되어 다음 질문에 참고됩니다.":"분석에 실패했습니다. 선택 사례는 보존했습니다.")
                                Button("특징 분석 다시 시도") { controller.retry(batch.id,selection:selection()) }
                                    .disabled(controller.analyzing || !controller.state.enabled || controller.state.activeVersion?.batchIDs.contains(batch.id) != true)
                            }.font(.system(size:12*scale))
                        }
                        DisclosureGroup("평가한 질문과 제외 이유") {
                            ForEach(batch.items) { item in
                                VStack(alignment:.leading,spacing:4) {
                                    Text((item.rating == .liked ? "✓ ":item.rating == .excluded ? "− ":"· ")+item.question)
                                    if item.reason != .none { Text("내가 선택한 이유 · "+item.reason.title).foregroundStyle(teal) }
                                    if !item.editedQuestion.isEmpty { Text("내 수정 · "+item.editedQuestion) }
                                    if let inference = batch.analysis?.inferences.first(where:{$0.itemID == item.id}) {
                                        Text("AI 추정 · "+inference.hypothesis).foregroundStyle(.secondary)
                                    }
                                }.font(.system(size:12*scale)).padding(.vertical,5)
                            }
                        }.font(.system(size:12*scale))
                    }.padding(12).background(Color.black.opacity(0.025),in:RoundedRectangle(cornerRadius:8))
                }
            }.padding(.trailing,8)
        }
    }
}
