import Foundation

private enum DocumentStep {
    case analyze
    case draft(DocumentNotes.Plan?)
    case review(DocumentNotes.Plan, String)

    var label: String {
        switch self {
        case .analyze: return "메모 의도 분석 · 전체 전사 검색"
        case .draft: return "최종 문서 작성"
        case .review: return "메모별 누락 검사 · 보완"
        }
    }
}

@MainActor extension LectureModel {
    // Final documents belong to their record, not to whichever record is selected.
    func startFinalDocument() {
        guard !captureActive, !captureBusy, !importingAudio else { return }
        persist() // Include staged personal notes before taking the generation snapshot.
        let target = run, snapshot = session, path = run.path
        guard !importingAudio, !captureActive, !captureBusy, !mediaCleanupPaths.contains(path),
              !snapshot.paragraphs.isEmpty, documentTokens[path] == nil,
              !(noteEditing && noteEditTarget == "document") else { return }
        selectedTab = "document"; documentAfterAnalysis = false; aiError = ""
        do {
            let token = UUID(); documentTokens[path] = token; documentBusy = true
            try setDocumentGeneration("running", error: nil, target: target, sessionID: snapshot.id)
            let step: DocumentStep = snapshot.writtenPersonalNotes.isEmpty ? .draft(nil) : .analyze
            try requestFinalDocument(snapshot: snapshot, target: target, token: token, step: step,
                                     selection: modelSelection(for: .document))
        } catch {
            finishDocumentJob(path)
            try? setDocumentGeneration("failed", error: error.localizedDescription, target: target, sessionID: snapshot.id)
            aiError = error.localizedDescription
        }
    }

    private func requestFinalDocument(snapshot: LectureSession, target: URL, token: UUID,
                                      step: DocumentStep, selection: AIModelSelection, retry: String? = nil) throws {
        let path = target.path
        let provider = selection.provider, model = selection.model, attempt = retry == nil ? 0 : 1
        var prompt: String
        switch step {
        case .analyze: prompt = try DocumentNotes.analysis(snapshot)
        case .draft(let plan): prompt = try FinalDocumentMethod.prompt(session:snapshot, project:project, plan:plan)
        case .review(let plan, let draft): prompt = try DocumentNotes.review(draft, plan:plan, session:snapshot)
        }
        if let retry { prompt += "\n직전 응답 오류: " + retry + "\n위 규칙대로 전체 응답을 다시 작성하라." }
        if case .draft = step {
            try prompt.write(to: target.appendingPathComponent("final-document-prompt.txt"), atomically:true, encoding:.utf8)
        }
        documentStages[path] = step.label + (retry == nil ? "" : " · 재시도")
        let job = documentAI.request(provider: provider, model: model, effort: selection.effort, prompt: prompt, timeout: FinalDocumentMethod.timeout, automatic: false) { [weak self] result in
            guard let self, self.documentTokens[path] == token else { return }
            do {
                let response = try result.get()
                if case .draft = step {
                    try response.write(to: target.appendingPathComponent("final-document-response.txt"), atomically:true, encoding:.utf8)
                }
                guard var latest = self.documentSession(at: target), latest.id == snapshot.id else {
                    throw FinalDocumentMethod.error("대상 기록이 이동되었거나 삭제됐습니다.")
                }
                let currentNotes = target == self.run ? self.personalNoteDrafts.notes(in: latest) : (latest.personalNotes ?? [])
                guard currentNotes == (snapshot.personalNotes ?? []),
                      latest.documentEditedAt == snapshot.documentEditedAt,
                      latest.paragraphs.map({ [$0.id, String($0.start), String($0.end), $0.effectiveText] }) == snapshot.paragraphs.map({ [$0.id, String($0.start), String($0.end), $0.effectiveText] }) else {
                    throw FinalDocumentMethod.error("작성 중 전사·메모·문서가 바뀌었습니다. 최신 내용으로 다시 정리해 주세요.")
                }
                var next: DocumentStep?
                var output: (String, DocumentNoteReview?)?
                do {
                    switch step {
                    case .analyze:
                        next = .draft(try DocumentNotes.parsePlan(response, session:snapshot))
                    case .draft(let plan):
                        let draft = try FinalDocumentMethod.markdown(response)
                        if let plan { next = .review(plan, draft) }
                        else { output = (draft, nil) }
                    case .review(let plan, let draft):
                        output = try DocumentNotes.apply(response, draft:draft, plan:plan, session:snapshot)
                    }
                } catch {
                    guard retry == nil else { throw error }
                    try self.requestFinalDocument(snapshot:snapshot, target:target, token:token, step:step,
                                                  selection:selection, retry:error.localizedDescription)
                    return
                }
                if let next {
                    try self.requestFinalDocument(snapshot:snapshot, target:target, token:token, step:next, selection:selection)
                    return
                }
                guard let (markdown, review) = output else { throw FinalDocumentMethod.error("최종 문서가 비어 있습니다.") }
                latest.documentNoteReview = review
                // Reload/merge so a generated title, answer or chat written while
                // the document was running is never replaced by the old snapshot.
                latest.document = markdown; latest.documentCoverage = nil
                latest.closedAt = latest.closedAt ?? Date().timeIntervalSince1970
                latest.documentEditedAt = nil; latest.documentGenerationState = "complete"
                latest.documentGenerationError = nil; latest.documentGenerationUpdatedAt = Date().timeIntervalSince1970
                latest.documentMethodVersion = FinalDocumentMethod.version
                // Creating a document while paused bypasses finishRecording().
                // Save the fallback with the document, then start exactly one title job.
                let needsTitle = latest.hasDefaultTitle && latest.prepareAutomaticTitle()
                try self.storeDocumentSession(latest, at: target)
                if needsTitle {
                    self.requestPreparedTitle(for: HistoryEntry(run: target, session: latest))
                }
                self.writeDocumentAudit(latest, target: target, provider: provider, model: model, attempt: attempt)
                self.finishDocumentJob(path)
                if self.run == target { self.captureStatus = "기록 종료 · 최종 문서가 저장됐습니다" }
                self.runPostDocumentHook(target: target)
                self.cleanupFinalMedia(for: HistoryEntry(run: target, session: latest))
            } catch {
                self.finishDocumentJob(path)
                let failure = step.label + " 실패 · " + error.localizedDescription
                try? self.setDocumentGeneration("failed", error: failure, target: target, sessionID: snapshot.id)
                if let latest = self.documentSession(at: target) {
                    self.writeDocumentAudit(latest, target: target, provider: provider, model: model, attempt: attempt)
                }
                if self.run == target {
                    self.aiError = failure
                    self.captureStatus = "기록 종료 · 최종 문서 다시 시도 필요"
                }
            }
        }
        if documentTokens[path] == token { documentJobs[path] = job }
    }

    func documentSession(at target: URL) -> LectureSession? {
        target == run ? session : try? LectureStore.load(target)
    }

    func storeDocumentSession(_ value: LectureSession, at target: URL) throws {
        // Saving requires an existing run. A late callback cannot recreate trash.
        guard FileManager.default.fileExists(atPath: target.appendingPathComponent("session-v2.json").path) else {
            throw FinalDocumentMethod.error("원래 기록을 찾을 수 없습니다.")
        }
        try persistence.save(value, in: target)
        if target == run && session.id == value.id { session = value }
        if let index = history.firstIndex(where: { $0.run == target }) { history[index] = HistoryEntry(run: target, session: value) }
    }

    func setDocumentGeneration(_ state: String, error: String?, target: URL, sessionID: String) throws {
        guard var current = documentSession(at: target), current.id == sessionID else { return }
        current.documentGenerationState = state; current.documentGenerationError = error
        current.documentGenerationUpdatedAt = Date().timeIntervalSince1970
        try storeDocumentSession(current, at: target)
        writeDocumentAudit(current, target: target)
    }

    func writeDocumentAudit(_ value: LectureSession, target: URL, provider: String = "", model: String = "", attempt: Int = 0) {
        let audit: [String: Any] = ["session_id": value.id, "state": value.documentGenerationState ?? "",
            "error": value.documentGenerationError ?? "", "updated_at": value.documentGenerationUpdatedAt ?? 0,
            "method": FinalDocumentMethod.version, "provider": provider, "model": model, "attempt": attempt,
            "timeout_seconds": FinalDocumentMethod.timeout, "input_paragraphs": value.paragraphs.count,
            "input_transcript_characters": value.paragraphs.reduce(0) { $0 + $1.effectiveText.count },
            "output_characters": value.document.count]
        if let data = try? JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: target.appendingPathComponent("document-generation.json"), options: .atomic)
        }
    }

    func finishDocumentJob(_ path: String) {
        documentStages.removeValue(forKey: path)
        documentTokens.removeValue(forKey: path); documentJobs.removeValue(forKey: path)
        if run.path == path { documentBusy = false; documentAfterAnalysis = false }
    }

    func recoverInterruptedDocuments() {
        for entry in history where entry.session.documentGenerationState == "running" {
            try? setDocumentGeneration("interrupted", error: "이전 앱 종료로 문서 작성이 중단됐습니다. 다시 시도해 주세요.", target: entry.run, sessionID: entry.session.id)
        }
    }

    func interruptFinalDocuments() {
        for path in Array(documentTokens.keys) {
            let target = URL(fileURLWithPath: path)
            documentAI.cancel(documentJobs[path]); finishDocumentJob(path)
            if let current = documentSession(at: target) {
                try? setDocumentGeneration("interrupted", error: "앱 종료로 문서 작성이 중단됐습니다. 다시 시도해 주세요.", target: target, sessionID: current.id)
            }
        }
        documentAI.cancelAll()
    }

    // Save invalidation before a resumed capture can create even its first WAV.
    // A failed device start must never leave new media under an old completion.
    func invalidateFinalDocumentForCapture() throws {
        if session.closedAt != nil || session.documentGenerationState == "complete" {
            var latest = session; latest.closedAt = nil
            if !latest.document.isEmpty {
                latest.documentGenerationState = "outdated"; latest.documentGenerationError = nil
                latest.documentGenerationUpdatedAt = Date().timeIntervalSince1970
            }
            try storeDocumentSession(latest, at: run)
        }
        try FileManager.default.createDirectory(at: run.appendingPathComponent("audio"), withIntermediateDirectories: true)
    }

    func cleanupCompletedMedia() {
        for entry in history { cleanupFinalMedia(for: entry) }
    }

    func cleanupFinalMedia(for entry: HistoryEntry) {
        let target = entry.run, value = entry.session, path = target.path
        guard value.documentGenerationState == "complete", value.closedAt != nil, !value.document.isEmpty,
              (value.audioImport == nil || value.audioImport?.state == "complete"), documentTokens[path] == nil,
              !mediaCleanupPaths.contains(path),
              !(target == run && (captureActive || captureBusy || importingAudio)),
              FinalMediaCleanup.needsCleanup(target) else { return }
        mediaCleanupPaths.insert(path)
        if target == run { playback.stop() }
        let root = project.appendingPathComponent("200 Work/Runs")
        let exported = value.finalDocumentMarkdown
        mediaCleanupQueue.async { [weak self] in
            let result = Result {
                try FinalMediaCleanup.remove(in: target, under: root, sessionID: value.id,
                    document: value.document, exportedDocument: exported)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mediaCleanupPaths.remove(path)
                guard self.run == target else { return }
                self.playback.load(run: target, recordID: value.id)
                switch result {
                case .success:
                    self.frameImage = nil; self.lastFramePath = nil
                    self.screenStatus = "최종 문서 저장 · 원본 정리됨"
                    self.captureStatus = "최종 문서 저장 · 원본 정리 완료"
                case .failure(let error):
                    self.captureError = "최종 문서는 저장됐지만 원본 정리에 실패했습니다: " + error.localizedDescription
                }
            }
        }
    }
}
