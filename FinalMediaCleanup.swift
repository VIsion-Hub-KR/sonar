import Foundation
import CryptoKit

// This boundary is shared by the app and the one-time cleanup tool. It never
// accepts arbitrary filenames from a transcript, metadata or the user interface.
enum FinalMediaCleanup {
    static let directories = ["frames", "audio", "recordings", "imports"]
    struct Receipt: Codable, Sendable {
        var session_id: String
        var state: String
        var at: Double
        var document_sha256: String
        var removed_directories: [String]
        var error: String?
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
