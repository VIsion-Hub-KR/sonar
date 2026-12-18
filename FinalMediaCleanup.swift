import Foundation
import CryptoKit

// This boundary is shared by the app and the one-time cleanup tool. It never
// accepts arbitrary filenames from a transcript, metadata or the user interface.
enum FinalMediaCleanup {
    // User decision 2026-12-18: keep the recording, drop screen images. Screen frames,
    // the 1-minute speech chunks (a copy of the recording) and import copies go;
    // recordings/*.wav become 64 kbps MP3 beside their metadata.
    static let directories = ["frames", "audio", "imports"]
    static let recordings = "recordings"
    static let mp3Bitrate = 64
    struct Receipt: Codable, Sendable {
        var session_id: String
        var state: String
        var at: Double
        var document_sha256: String
        var removed_directories: [String]
        var converted_recordings: [String]? = nil
        var error: String?
    }
    // Homebrew LAME on a local build. Without an encoder the WAV is kept as is.
    static let encoder = ["/opt/homebrew/bin/lame", "/usr/local/bin/lame"].first { FileManager.default.isExecutableFile(atPath: $0) }
    static func pendingWAVs(in run: URL) -> [URL] {
        guard encoder != nil else { return [] }
        let directory = run.appendingPathComponent(recordings)
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    static func needsCleanup(_ run: URL) -> Bool {
        directories.contains { FileManager.default.fileExists(atPath: run.appendingPathComponent($0).path) }
            || !pendingWAVs(in: run).isEmpty
    }
    // Encode to a temporary name, check the result, then point the metadata at the
    // MP3 and remove the WAV. Any failure leaves the WAV untouched.
    static func convert(_ wav: URL) throws -> String {
        let fm = FileManager.default
        guard let encoder, try wav.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              let bytes = (try fm.attributesOfItem(atPath: wav.path)[.size] as? NSNumber)?.intValue, bytes > 44 else {
            throw failure("녹음본을 MP3로 바꾸지 못했습니다: " + wav.lastPathComponent)
        }
        let mp3 = wav.deletingPathExtension().appendingPathExtension("mp3")
        let partial = wav.deletingPathExtension().appendingPathExtension("mp3.part")
        try? fm.removeItem(at: partial)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: encoder)
        process.arguments = ["--quiet", "-b", String(mp3Bitrate), "--cbr", wav.path, partial.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        // 16 kHz PCM16 mono is 32,000 bytes a second.
        let duration = Double(bytes-44)/32_000
        let expected = duration*Double(mp3Bitrate)*125
        guard process.terminationStatus == 0,
              let written = (try? fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.doubleValue,
              written > expected*0.9 else {
            try? fm.removeItem(at: partial)
            throw failure("녹음본 MP3 변환을 확인하지 못해 WAV를 보존했습니다: " + wav.lastPathComponent)
        }
        let metaURL = wav.deletingPathExtension().appendingPathExtension("json")
        var meta = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: metaURL))) as? [String: Any]) ?? [:]
        let start = meta["start"] as? Double ?? 0
        meta["end"] = start+duration; meta["file"] = mp3.lastPathComponent
        meta["format"] = "MP3 \(mp3Bitrate) kbps mono 16kHz (from " + (meta["format"] as? String ?? "PCM16 mono") + ")"
        if fm.fileExists(atPath: mp3.path) { try fm.removeItem(at: mp3) }
        try fm.moveItem(at: partial, to: mp3)
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: metaURL, options: .atomic)
        try fm.removeItem(at: wav)
        return mp3.lastPathComponent
    }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "FinalMediaCleanup", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    @discardableResult static func remove(in run: URL, under root: URL, sessionID: String,
                                         document: String, exportedDocument: String) throws -> Receipt {
        let fm = FileManager.default
        let target = run.standardizedFileURL, parent = root.standardizedFileURL
        guard target.deletingLastPathComponent() == parent,
              target.resolvingSymlinksInPath().deletingLastPathComponent() == parent.resolvingSymlinksInPath(),
              try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw failure("원본 정리 대상이 기록 폴더 밖이거나 링크입니다.")
        }
        let sessionURL = target.appendingPathComponent("session-v2.json")
        let markdownURL = target.appendingPathComponent("강의 노트.md")
        func verifySavedDocument() throws {
            let savedMarkdown = try String(contentsOf: markdownURL, encoding: .utf8)
            guard !document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !exportedDocument.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL)) as? [String: Any],
                  saved["id"] as? String == sessionID, saved["documentGenerationState"] as? String == "complete",
                  saved["document"] as? String == document, saved["closedAt"] is NSNumber,
                  (saved["audioImport"] == nil || (saved["audioImport"] as? [String: Any])?["state"] as? String == "complete"),
                  (savedMarkdown == exportedDocument || savedMarkdown == document) else {
                throw failure("종료된 기록의 최종 문서 저장을 확인하지 못해 원본을 보존했습니다.")
            }
            let capture = target.appendingPathComponent("capture-state.json")
            if fm.fileExists(atPath: capture.path) {
                guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: capture)) as? [String: Any],
                      saved["active"] as? Bool != true else {
                    throw failure("녹음 중인 기록의 원본은 정리하지 않습니다.")
                }
            }
        }
        var receipt = Receipt(session_id: sessionID, state: "running", at: Date().timeIntervalSince1970,
            document_sha256: SHA256.hash(data: Data(document.utf8)).map { String(format: "%02x", $0) }.joined(),
            removed_directories: [], error: nil)
        let receiptURL = target.appendingPathComponent("media-cleanup.json")
        func saveReceipt() throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipt).write(to: receiptURL, options: .atomic)
        }
        do {
            try verifySavedDocument()
            // Validate every top-level target before removing the first one.
            for name in directories {
                let url = target.appendingPathComponent(name)
                if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                    throw failure("원본 폴더가 링크여서 정리하지 않았습니다: " + name)
                }
            }
            try saveReceipt()
            let recordings = target.appendingPathComponent(Self.recordings)
            if let values = try? recordings.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                throw failure("녹음 폴더가 링크여서 정리하지 않았습니다.")
            }
            for wav in pendingWAVs(in: target) {
                try verifySavedDocument()
                receipt.converted_recordings = (receipt.converted_recordings ?? []) + [try convert(wav)]
            }
            for name in directories {
                try verifySavedDocument()
                let url = target.appendingPathComponent(name)
                if fm.fileExists(atPath: url.path) {
                    // FileManager unlinks nested symlinks; it does not follow
                    // them into the user's external original audio file.
                    try fm.removeItem(at: url)
                    receipt.removed_directories.append(name)
                }
            }
            receipt.state = "complete"; receipt.at = Date().timeIntervalSince1970
            try saveReceipt()
            return receipt
        } catch {
            receipt.state = "failed"; receipt.error = error.localizedDescription; receipt.at = Date().timeIntervalSince1970
            try? saveReceipt()
            throw error
        }
    }
}
