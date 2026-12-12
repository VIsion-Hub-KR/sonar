import Foundation
import SwiftUI

@MainActor extension LectureModel {
    func recoverInterruptedAudioImports() {
        for index in history.indices where history[index].session.audioImport?.state == "processing" {
            var value = history[index].session
            value.audioImport?.state = "interrupted"
            value.audioImport?.error = "가져오는 도중 앱이 종료됐습니다. 완료된 음성과 전사는 보관했습니다. 원본 파일을 다시 가져와 새 기록을 만들 수 있습니다."
            value.closedAt = Date().timeIntervalSince1970
            value.elapsed = LectureAudioClip.scan(history[index].run).map(\.end).max() ?? value.paragraphs.map(\.end).max() ?? 0
            do {
                try persistence.save(value, in: history[index].run)
                history[index] = HistoryEntry(run: history[index].run, session: value)
            } catch { captureError = "가져오기 상태 복구에 실패했습니다: " + error.localizedDescription }
        }
    }

    func importAudio(_ source: URL) async {
        guard !captureActive, canCreateSession, audioImportWorker == nil else {
            captureError = "녹음을 일시정지하거나 입력 전환이 끝난 뒤 음성 파일을 가져와 주세요."; return
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        await newSession()
        playback.stop(); captureBusy = true; importingAudio = true
        audioImportProgress.fraction = 0; audioImportProgress.message = "음성 파일을 가져오고 있습니다"
        let id = session.id, target = run
        let fileDates = try? source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        session.audioImport = AudioImportMetadata(filename: source.lastPathComponent,
            originalPath: "imports/"+source.lastPathComponent, state: "processing",
            recordedAt: (AudioFileImport.filenameDate(source.lastPathComponent) ?? fileDates?.creationDate ?? fileDates?.contentModificationDate)?.timeIntervalSince1970)
        session.title = TitleMethod.dated(source.deletingPathExtension().lastPathComponent, for: session)
        session.generatedTitle = session.title
        captureStatus = "음성 파일 가져오는 중"; screenStatus = "가져온 음성 · 화면 없음"
        selectedTab = "transcript"; persist()
        let words = vocabulary.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let worker = Task.detached(priority: .utility) { [self] in
            try await AudioFileImport.process(source: source, run: target, words: words, progress: { fraction, message in
                await MainActor.run {
                    guard self.session.id == id else { return }
                    self.audioImportProgress.fraction = fraction; self.audioImportProgress.message = message
                }
            }, commit: { paragraphs in
                await MainActor.run {
                    guard self.session.id == id else { return }
                    for row in paragraphs { self.session.commit(row) }
                    self.persistSoon()
                }
            })
        }
        audioImportWorker = worker
        do {
            let result = try await worker.value
            session.elapsed = result.duration; session.audioImport?.duration = result.duration
            session.audioImport?.state = "complete"
            if result.paragraphs == 0 {
                session.audioImport?.state = "noSpeech"
                captureError = "말소리를 찾지 못했습니다. 가져온 음성을 재생해 확인해 주세요."
                session.audioImport?.error = captureError
            }
            audioImportProgress.fraction = 1
            captureStatus = "음성 가져오기 완료"
        } catch {
            let cancelled = worker.isCancelled || error is CancellationError
            session.audioImport?.state = cancelled ? "cancelled" : "failed"
            session.audioImport?.error = cancelled ? "가져오기를 취소했습니다. 보관된 원본과 완료된 전사는 남아 있습니다." : error.localizedDescription
            captureError = session.audioImport?.error ?? "음성 가져오기에 실패했습니다."
            captureStatus = cancelled ? "가져오기 취소됨" : "가져오기 실패"
            session.elapsed = LectureAudioClip.scan(target).map(\.end).max() ?? session.paragraphs.map(\.end).max() ?? 0
        }
        session.closedAt = Date().timeIntervalSince1970
        audioImportWorker = nil; importingAudio = false; captureBusy = false
        persist(); playback.load(run: target, recordID: id)
        if autoAnalysis && !session.paragraphs.isEmpty {
            requestTitle(for: HistoryEntry(run: target, session: session))
            requestAnalysis(force: true); requestRecommendations()
        }
    }

    func cancelAudioImport() { audioImportWorker?.cancel() }
    func stopAudioImport() async {
        guard let worker = audioImportWorker else { return }
        worker.cancel(); _ = try? await worker.value
        // importAudio owns the final session save and status transition.
        while importingAudio { await Task.yield() }
    }
}

struct AudioImportStatusView: View {
    @ObservedObject var progress: AudioImportProgress
    let cancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(progress.message).font(.caption).lineLimit(1)
                Spacer()
                Text("\(Int(progress.fraction*100))%").font(.caption).monospacedDigit()
                Button("취소", action: cancel).controlSize(.small)
            }
            ProgressView(value: progress.fraction)
        }.padding(.vertical, 8)
    }
}
