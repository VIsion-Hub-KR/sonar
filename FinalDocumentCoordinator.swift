import Foundation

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
            let prompt = try FinalDocumentMethod.prompt(session: snapshot, project: project)
            let token = UUID(); documentTokens[path] = token; documentBusy = true
            try setDocumentGeneration("running", error: nil, target: target, sessionID: snapshot.id)
            try prompt.write(to: target.appendingPathComponent("final-document-prompt.txt"), atomically: true, encoding: .utf8)
            let selectedModel = modelSelection(for: .document)
            requestFinalDocument(snapshot: snapshot, target: target, token: token, prompt: prompt,
                                 provider: selectedModel.provider, model: selectedModel.model, effort: selectedModel.effort, attempt: 0)
        } catch {
            documentTokens.removeValue(forKey: path); documentBusy = false
            try? setDocumentGeneration("failed", error: error.localizedDescription, target: target, sessionID: snapshot.id)
            aiError = error.localizedDescription
        }
    }

    func requestFinalDocument(snapshot: LectureSession, target: URL, token: UUID, prompt: String,
                              provider: String, model: String, effort: String = "", attempt: Int) {
        let path = target.path
        let job = documentAI.request(provider: provider, model: model, effort: effort, prompt: prompt, timeout: FinalDocumentMethod.timeout, automatic: false) { [weak self] result in
            guard let self, self.documentTokens[path] == token else { return }
            do {
                let response = try result.get()
                try response.write(to: target.appendingPathComponent("final-document-response.txt"), atomically: true, encoding: .utf8)
                let markdown: String
                do { markdown = try FinalDocumentMethod.markdown(response) }
                catch {
                    if attempt == 0 {
                        self.requestFinalDocument(snapshot: snapshot, target: target, token: token,
                            prompt: prompt + "\n직전 응답의 형식 오류: " + error.localizedDescription + "\n위의 출력 규칙을 지켜 완성된 Markdown을 다시 작성하라.",
                            provider: provider, model: model, effort: effort, attempt: 1)
                        return
                    }
                    throw error
                }
                guard var latest = self.documentSession(at: target), latest.id == snapshot.id else {
                    throw FinalDocumentMethod.error("대상 기록이 이동되었거나 삭제됐습니다.")
                }
                let currentNotes = target == self.run ? self.personalNoteDrafts.notes(in: latest) : (latest.personalNotes ?? [])
                guard currentNotes == (snapshot.personalNotes ?? []),
                      latest.documentEditedAt == snapshot.documentEditedAt,
                      latest.paragraphs.map({ [$0.id, String($0.start), String($0.end), $0.effectiveText] }) == snapshot.paragraphs.map({ [$0.id, String($0.start), String($0.end), $0.effectiveText] }) else {
                    throw FinalDocumentMethod.error("작성 중 전사·메모·문서가 바뀌었습니다. 초안은 보관했습니다. 최신 내용으로 다시 정리해 주세요.")
                }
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
                try? self.setDocumentGeneration("failed", error: error.localizedDescription, target: target, sessionID: snapshot.id)
                if let latest = self.documentSession(at: target) {
                    self.writeDocumentAudit(latest, target: target, provider: provider, model: model, attempt: attempt)
                }
                if self.run == target {
                    self.aiError = error.localizedDescription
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
