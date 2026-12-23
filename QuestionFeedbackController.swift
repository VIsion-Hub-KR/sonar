import Foundation
import Combine

// All disk encoding and writes use one utility queue. Checkboxes and editor
// drafts only redraw this controller's small evaluation view, never LectureModel.
final class QuestionFeedbackDisk {
    let url: URL
    private let queue = DispatchQueue(label:"lecture.question-feedback.disk",qos:.utility)
    init(project:URL) { url = project.appendingPathComponent("200 Work/QuestionFeedback/feedback.json") }
    func read(_ completion:@escaping (Result<QuestionFeedbackState,Error>) -> Void) {
        queue.async {
            do {
                let value: QuestionFeedbackState
                if FileManager.default.fileExists(atPath:self.url.path) {
                    value = try JSONDecoder().decode(QuestionFeedbackState.self,from:Data(contentsOf:self.url))
                    guard value.schemaVersion == 1 else { throw QuestionFeedbackMethod.error("지원하지 않는 평가 파일 버전입니다.") }
                } else { value = QuestionFeedbackState() }
                completion(.success(value))
            } catch { completion(.failure(error)) }
        }
    }
    func write(_ state:QuestionFeedbackState, completion:@escaping (Error?) -> Void = { _ in }) {
        queue.async {
            do {
                try FileManager.default.createDirectory(at:self.url.deletingLastPathComponent(),withIntermediateDirectories:true)
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(state).write(to:self.url,options:.atomic); completion(nil)
            } catch { completion(error) }
        }
    }
    func flush() { queue.sync {} }
}

@MainActor final class QuestionFeedbackController: ObservableObject {
    @Published private(set) var state = QuestionFeedbackState()
    @Published private(set) var loaded = false
    @Published private(set) var storageError = ""
    @Published private(set) var status = ""
    @Published private(set) var analyzing = false
    @Published private(set) var manualError = ""
    let disk: QuestionFeedbackDisk
    let ai: AIClient
    private var saveDelay: Task<Void,Never>?
    private var job: UUID?
    private var token: UUID?
    private var pending: [(String,AIModelSelection)] = []
    private var writable = false
    // Dependency injection exercises the entire persistence/analysis flow
    // without charging an account or writing to real records.
    var analysisRunner: ((String,AIModelSelection,@escaping(Result<String,Error>)->Void)->UUID)?
    init(project:URL) {
        disk = QuestionFeedbackDisk(project:project); ai = AIClient(project:project)
        disk.read { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let state): self.state = state; self.writable = true
                case .failure(let error): self.storageError = "평가 파일을 읽지 못했습니다. 원본은 보존했습니다. "+error.localizedDescription
                }
                self.loaded = true
            }
        }
    }
    func context(recordID:String,queries:[String]) -> QuestionPreferenceContext {
        guard loaded, writable else { return .empty }
        return QuestionFeedbackMethod.context(state,recordID:recordID,queries:queries)
    }
    func begin(_ batch:QuestionFeedbackBatch) {
        guard loaded, writable, state.draft == nil, !batch.items.isEmpty else { return }
        var draft = batch
        let previous = Dictionary(state.effectiveItems().map { ($0.key,$0) },uniquingKeysWith:{a,_ in a})
        for i in draft.items.indices {
            if let old = previous[draft.items[i].key] {
                draft.items[i].rating = old.rating; draft.items[i].reason = old.reason; draft.items[i].editedQuestion = old.editedQuestion
                draft.items[i].userComment = old.userComment
            }
        }
        state.draft = draft; saveSoon()
    }
    func editItem(_ id:String, change:(inout QuestionFeedbackItem)->Void) {
        guard writable, let i = state.draft?.items.firstIndex(where:{ $0.id == id }) else { return }
        change(&state.draft!.items[i]); saveSoon()
    }
    func setAllReviewed(_ value:Bool) { guard writable else { return }; state.draft?.allReviewed = value; saveSoon() }
    func discardDraft() { guard writable else { return }; state.draft = nil; saveNow() }
    @discardableResult func submit(selection:AIModelSelection) -> String? {
        guard writable, let id = state.submitDraft() else { return nil }
        status = "평가를 저장하고 있습니다"
        saveNow { [weak self] error in
            guard let self else { return }
            if error == nil {
                self.status = "선택 결과를 반영했습니다. 좋은 특징을 분석합니다."
                self.analyze(id,selection:selection)
            }
        }
        return id
    }
    func setEnabled(_ enabled:Bool) {
        guard writable else { return }; state.enabled = enabled
        if !enabled { cancelAnalysis() }
        status = enabled ? "다음 질문부터 평가를 참고합니다" : "평가 참고를 껐습니다"; saveNow()
    }
    func reset() {
        guard writable else { return }; cancelAnalysis()
        state.manualPreferences = nil
        state.makeVersion(batchIDs:[],note:"선호 초기화 · 이전 평가는 보존")
        status = "선호를 초기화했습니다. 학습 기록에서 되돌릴 수 있습니다."; saveNow()
    }
    func restore(_ id:String) {
        guard writable else { return }; cancelAnalysis(); state.restoreVersion(id)
        status = "선택한 선호 버전으로 되돌렸습니다"; saveNow()
    }
    func beginManual(recordID:String,title:String) {
        guard loaded,writable,state.manualDraft == nil else { return }
        state.manualDraft = QuestionManualPreference(recordID:recordID,recordTitle:title);manualError = "";saveSoon()
    }
    func editManualDraft(change:(inout QuestionManualPreference)->Void) {
        guard writable,state.manualDraft != nil else { return };change(&state.manualDraft!);manualError = "";saveSoon()
    }
    func editManual(_ id:String) {
        guard writable,state.manualDraft == nil,let entry=(state.manualPreferences ?? []).first(where:{$0.id == id}) else { return }
        state.manualDraft = entry;manualError = "";saveSoon()
    }
    func discardManualDraft() { guard writable else { return };state.manualDraft = nil;manualError = "";saveNow() }
    @discardableResult func saveManual() -> Bool {
        guard writable,state.manualDraft != nil else { return false }
        let enabled=state.manualDraft?.enabled == true
        do { try state.saveManualDraft();manualError = "";status = enabled ? "직접 입력한 기준·예시를 다음 질문부터 참고합니다":"직접 입력을 저장했습니다. 이 항목은 사용 꺼짐 상태입니다.";saveNow();return true }
        catch {manualError = error.localizedDescription;return false}
    }
    func setManualEnabled(_ id:String,_ enabled:Bool) {
        guard writable,var entries=state.manualPreferences,let i=entries.firstIndex(where:{$0.id == id}) else {return}
        entries[i].enabled=enabled
        guard entries.filter({$0.enabled && $0.kind == .criterion}).count <= 20 else {manualError="사용 중인 선호 기준은20개까지입니다.";return}
        state.manualPreferences=entries;state.makeVersion(batchIDs:state.activeVersion?.batchIDs ?? [],note:"직접 입력 기준·예시 사용 변경");saveNow()
    }
    func removeManual(_ id:String) {
        guard writable else {return};state.manualPreferences?.removeAll{$0.id == id}
        state.makeVersion(batchIDs:state.activeVersion?.batchIDs ?? [],note:"직접 입력 기준·예시 삭제");saveNow()
    }
    func revoke(_ id:String) {
        guard writable else { return }; cancelAnalysis(); state.revoke(id)
        status = "이 평가를 취소했습니다"; saveNow()
    }
    func retry(_ id:String,selection:AIModelSelection) {
        guard writable, state.enabled else { return }
        saveNow { [weak self] error in if error == nil { self?.analyze(id,selection:selection) } }
    }
    func analyze(_ id:String,selection:AIModelSelection) {
        guard writable, state.enabled, let batch = state.batches.first(where:{$0.id == id && $0.revokedAt == nil}),
              state.activeVersion?.batchIDs.contains(id) == true, batch.analysis == nil else { return }
        if analyzing {
            if !pending.contains(where:{$0.0 == id}) { pending.append((id,selection)) }; return
        }
        let snapshot = state, nonce = UUID(); token = nonce; analyzing = true; status = "선택한 질문의 좋은 특징을 분석하고 있습니다"
        let prompt = QuestionFeedbackMethod.analysisPrompt(batch:batch,state:snapshot)
        let completion: (Result<String,Error>)->Void = { [weak self] result in
            guard let self, self.token == nonce else { return }
            self.job = nil; self.token = nil; self.analyzing = false
            guard let i = self.state.batches.firstIndex(where:{$0.id == id && $0.revokedAt == nil}) else { self.advance(); return }
            do {
                let value = try QuestionFeedbackMethod.decodeAnalysis(result.get(),batch:batch,state:snapshot)
                self.state.batches[i].analysis = value; self.state.batches[i].analysisError = nil
                self.state.batches[i].analysisProvider = selection.provider; self.state.batches[i].analysisModel = selection.model
                if self.state.activeVersion?.batchIDs.contains(id) == true {
                    self.state.makeVersion(batchIDs:self.state.activeVersion?.batchIDs ?? [],note:"질문 특징 분석 반영")
                }
                self.status = "평가와 분석을 다음 질문에 반영합니다"
            } catch {
                self.state.batches[i].analysisError = String(error.localizedDescription.prefix(500))
                self.status = "선택은 반영했습니다. 특징 분석은 다시 시도할 수 있습니다."
            }
            self.saveNow(); self.advance()
        }
        if let runner = analysisRunner { job = runner(prompt,selection,completion) }
        else { job = ai.request(provider:selection.provider,model:selection.model,effort:selection.effort,prompt:prompt,automatic:true,completed:completion) }
    }
    private func advance() {
        guard !pending.isEmpty else { return }; let next = pending.removeFirst(); analyze(next.0,selection:next.1)
    }
    func cancelAnalysis() {
        token = nil; pending.removeAll(); ai.cancel(job); job = nil; analyzing = false
    }
    func saveSoon() {
        // Bound saves even during continuous editing, as with personal notes.
        guard saveDelay == nil else { return }
        saveDelay = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(600)) } catch { return }
            guard !Task.isCancelled, let self else { return }; self.saveDelay = nil; self.saveNow()
        }
    }
    func saveNow(completion:((Error?)->Void)? = nil) {
        saveDelay?.cancel(); saveDelay = nil; guard writable else { return }
        disk.write(state) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.storageError = error.map { "평가를 저장하지 못했습니다. 다시 시도해 주세요. "+$0.localizedDescription } ?? ""
                completion?(error)
            }
        }
    }
    func shutdown() { cancelAnalysis(); saveNow(); disk.flush() }
}

@MainActor extension LectureModel {
    func feedbackBatch() -> QuestionFeedbackBatch {
        let items = session.recommendationHistory.sorted { ($0.number ?? 0) > ($1.number ?? 0) }.map { question in
            QuestionFeedbackItem(recordID:session.id,questionID:question.id,question:question.question,
                heard:QuestionPipeline.trigger(for:question,session:session)?.text ?? "",sourceIDs:question.sourceIDs,
                number:question.number,kind:question.angle,pipelineVersion:question.pipelineVersion,
                provider:question.generatedProvider,model:question.generatedModel)
        }
        return QuestionFeedbackBatch(recordID:session.id,title:session.title,items:items)
    }
}
