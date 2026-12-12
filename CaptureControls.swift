import Foundation

@MainActor extension LectureModel {
    var canToggleCaptureInputs: Bool { canCreateSession && documentTokens[run.path] == nil && !mediaCleanupPaths.contains(run.path) }
    var screenCaptureAction: String { screenCaptureEnabled ? "화면 캡처 끄기" : "화면 캡처 켜기" }
    var systemAudioAction: String { systemAudio ? "컴퓨터 소리 끄기" : "컴퓨터 소리 켜기" }
    var screenCaptureHelp: String {
        let target = displays.first(where: { $0.id == selectedDisplay })?.label ?? "모니터 미선택 · 설정에서 선택해 주세요"
        let status = screenCaptureEnabled ? (captureActive ? "캡처 중인 모니터: " : "캡처할 모니터: ") : "화면 캡처 꺼짐\n다시 켤 모니터: "
        return status + target + "\n클릭: " + screenCaptureAction + "\n우클릭: 화면 문맥 보기"
    }

    func toggleScreenCapture() async {
        guard canToggleCaptureInputs else { return }
        inputToggleBusy = true; defer { inputToggleBusy = false }
        let enabled = !screenCaptureEnabled
        do {
            try await audio.setScreenCaptureEnabled(enabled)
            screenCaptureEnabled = enabled
            captureControlDefaults.set(enabled, forKey: "captureScreenEnabled")
            if !enabled { frameImage = nil; visual = nil; lastFramePath = nil; lastVisualData = nil }
            screenStatus = enabled ? selectedDisplayName + (captureActive ? " · 화면 연결 중" : " · 대기") : "화면 캡처 꺼짐"
        } catch { captureError = "화면 캡처를 전환하지 못했습니다: " + error.localizedDescription }
    }

    func toggleSystemAudio() async {
        guard canToggleCaptureInputs else { return }
        inputToggleBusy = true; defer { inputToggleBusy = false }
        let enabled = !systemAudio
        await audio.setSystemAudioEnabled(enabled)
        systemAudio = enabled
        captureControlDefaults.set(enabled, forKey: "captureSystemAudio")
        if !enabled { captureMeter.accept("system", value: 0) }
        if captureActive { captureStatus = captureInputDescription }
    }
}
