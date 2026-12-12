import Foundation
import Speech

@MainActor final class NativeSpeechService {
    let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    var active: SFSpeechRecognitionTask?
    var current = ""
    var timeout: Timer?

    func authorize() async -> Bool {
        guard recognizer?.supportsOnDeviceRecognition == true else { return false }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    func processRequests(in run: URL) {
        guard active == nil, let recognizer, recognizer.supportsOnDeviceRecognition else { return }
        let requests = run.appendingPathComponent("native-asr")
        let files = (try? FileManager.default.contentsOfDirectory(at: requests, includingPropertiesForKeys: nil)) ?? []
        guard let input = files.filter({ $0.lastPathComponent.hasSuffix(".request.json") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            .first(where: { !FileManager.default.fileExists(atPath: $0.path.replacingOccurrences(of: ".request.json", with: ".result.json")) }),
              let data = try? Data(contentsOf: input),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let path = value["wav"] else { return }
        let wav = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard wav.path.hasPrefix(run.appendingPathComponent("audio").resolvingSymlinksInPath().path + "/") else { return }
        current = input.path
        let started = Date()
        let request = SFSpeechURLRecognitionRequest(url: wav)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        active = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.current == input.path else { return }
                if let result, result.isFinal {
                    self.finish(input, response: ["text": result.bestTranscription.formattedString,
                        "seconds": Date().timeIntervalSince(started), "engine": "apple-speech-on-device"])
                } else if let error {
                    let value = error as NSError
                    if value.code == 1110 || error.localizedDescription.localizedCaseInsensitiveContains("No speech detected") {
                        self.finish(input, response: ["text": "", "no_speech": true,
                            "seconds": Date().timeIntervalSince(started), "engine": "apple-speech-on-device"])
                    } else {
                        self.finish(input, response: ["error": error.localizedDescription, "code": value.code])
                    }
                }
            }
        }
        timeout = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.current == input.path else { return }
                self.active?.cancel()
                self.finish(input, response: ["error": "기기 내 음성 인식 응답 시간이 초과됐습니다."])
            }
        }
    }

    func finish(_ input: URL, response: [String: Any]) {
        let output = URL(fileURLWithPath: input.path.replacingOccurrences(of: ".request.json", with: ".result.json"))
        try? JSONSerialization.data(withJSONObject: response).write(to: output, options: .atomic)
        timeout?.invalidate(); timeout = nil
        active = nil; current = ""
    }

    func stop() {
        current = ""; timeout?.invalidate(); timeout = nil
        active?.cancel(); active = nil
    }
}
