import Foundation

// Keep typing autosaves off the UI thread and independent of the full lecture
// exports. Replay only newer note revisions, never an older session snapshot.
final class PersonalNoteAutosave {
    private let queue = DispatchQueue(label: "lecture.personal-note-autosave", qos: .utility)
    struct Snapshot: Codable { var sessionID: String; var notes: [PersonalNote] }
    static let filename = "personal-notes-autosave.json"
    func save(notes: [PersonalNote], sessionID: String, in run: URL, onFailure: @escaping (Error) -> Void) {
        queue.async {
            do {
                let data = try JSONEncoder().encode(Snapshot(sessionID: sessionID, notes: notes))
                try data.write(to: run.appendingPathComponent(Self.filename), options: .atomic)
            } catch { onFailure(error) }
        }
    }
    static func replay(in run: URL, into session: inout LectureSession) {
        guard let data = try? Data(contentsOf: run.appendingPathComponent(filename)),
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data), saved.sessionID == session.id else { return }
        var notes = session.personalNotes ?? []
        for note in saved.notes {
            if let index = notes.firstIndex(where: { $0.id == note.id }) {
                let current = notes[index]
                if max(note.updatedAt ?? note.createdAt, note.deletedAt ?? 0) > max(current.updatedAt ?? current.createdAt, current.deletedAt ?? 0) { notes[index] = note }
            } else { notes.append(note) }
        }
        if !notes.isEmpty { session.personalNotes = notes }
    }
    // Explicit drain is used by the isolated recovery checks, never per keystroke.
    func drain() { queue.sync {} }
}

struct PersonalNote: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var elapsed: Double
    var text = ""
    var createdAt = Date().timeIntervalSince1970
    var updatedAt: Double? = nil
    var deletedAt: Double? = nil
    static func parseTime(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let seconds = Int(parts.last!), seconds < 60 else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count, values.allSatisfy({ $0 >= 0 }), values.count == 2 || values[1] < 60 else { return nil }
        return values.reduce(0.0) { $0*60 + Double($1) }
    }
}

// The editor owns its live document. Draft text must not publish a change to
// the whole lecture (and rebuild a long final document) on every keystroke.
struct PersonalNoteDraftBuffer {
    struct Draft { var text: String; var updatedAt: Double }
    private var sessionID: String?
    private var drafts: [String: Draft] = [:]
    var isEmpty: Bool { drafts.isEmpty }
    @discardableResult mutating func stage(_ id: String, text: String, in session: LectureSession, now: Double = Date().timeIntervalSince1970) -> Bool {
        guard let note = session.personalNotes?.first(where: { $0.id == id && $0.deletedAt == nil }) else { return false }
        if sessionID != session.id { sessionID = session.id; drafts.removeAll() }
        guard (drafts[id]?.text ?? note.text) != text else { return false }
        drafts[id] = Draft(text: text, updatedAt: now); return true
    }
    func notes(in session: LectureSession) -> [PersonalNote] {
        var notes = session.personalNotes ?? []
        guard sessionID == session.id else { return notes }
        for index in notes.indices where notes[index].deletedAt == nil {
            if let draft = drafts[notes[index].id] {
                notes[index].text = draft.text
                notes[index].updatedAt = max(notes[index].updatedAt ?? 0, draft.updatedAt)
            }
        }
        return notes
    }
    mutating func discard(_ id: String) { drafts.removeValue(forKey:id) }
    mutating func takeNotes(in session: LectureSession) -> [PersonalNote]? {
        guard !drafts.isEmpty, sessionID == session.id else { return nil }
        let value = notes(in:session); drafts.removeAll(); return value
    }
}

extension LectureSession {
    var activePersonalNotes: [PersonalNote] { (personalNotes ?? []).filter { $0.deletedAt == nil } }
    var lastDeletedPersonalNote: PersonalNote? {
        (personalNotes ?? []).filter { $0.deletedAt != nil }.max { $0.deletedAt! < $1.deletedAt! }
    }
    var writtenPersonalNotes: [PersonalNote] {
        activePersonalNotes.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.elapsed, $0.createdAt) < ($1.elapsed, $1.createdAt) }
    }
    func paragraphs(near note: PersonalNote) -> [Paragraph] {
        let nearby = paragraphs.filter { $0.end >= note.elapsed-60 && $0.start <= note.elapsed+30 }
        return Array(nearby.sorted {
            abs(($0.start+$0.end)/2-note.elapsed) < abs(($1.start+$1.end)/2-note.elapsed)
        }.prefix(4)).sorted { $0.start < $1.start }
    }
    // Include the complete cumulative outline, not just its three-line core.
    // Distribute the bounded transcript budget over the entire lecture and
    // reserve detail for bookmarked passages instead of dropping early notes.
    func finalDocumentPayload() -> [String: Any] {
        let notes = writtenPersonalNotes
        let priority = Set(notes.flatMap { paragraphs(near: $0).map(\.id) })
        let preferred = paragraphs.filter { priority.contains($0.id) }
        let ordinary = paragraphs.filter { !priority.contains($0.id) }
        let priorityShare = preferred.isEmpty ? 0 : min(4000, 30000/max(1, preferred.count))
        var excerpts: [String: String] = [:]
        for row in preferred { excerpts[row.id] = String(row.effectiveText.prefix(priorityShare)) }
        let remaining = max(0, 60000-excerpts.values.reduce(0) { $0+$1.count })
        let share = min(4000, remaining/max(1, ordinary.count))
        for row in ordinary { excerpts[row.id] = String(row.effectiveText.prefix(share)) }
        let rows: [[String: Any]] = paragraphs.map { row in
            let excerpt = excerpts[row.id] ?? ""
            return ["id": row.id, "start": row.start, "end": row.end, "text": excerpt,
                    "text_truncated": excerpt.count < row.effectiveText.count]
        }
        return ["title": title, "cumulative_core": self.notes.summary,
                "cumulative_outline": CumulativeMethod.payload(self),
                "summary_sources": (liveBlocks ?? []).map { ["window_id": $0.id, "source_ids": $0.sourceIDs] as [String: Any] },
                "legacy_chapters": (chapters ?? []).map { ["title": $0.title, "source_ids": $0.sourceIDs, "bullets": $0.bullets.map { $0.markdown() }] as [String: Any] },
                "personal_notes": notes.map { note in
                    ["id": note.id, "elapsed": note.elapsed, "text": note.text,
                     "source_ids": paragraphs(near: note).map(\.id)] as [String: Any]
                }, "transcript": rows, "screen_evidence": screenEvidencePayload]
    }
    var finalDocumentMarkdown: String {
        // Compatibility for previously generated H3 time prefixes. Live notes
        // and original transcript timestamps remain untouched.
        FinalDocumentMethod.decorated(document.replacingOccurrences(of: #"(?m)^(###\s+)\[\d{1,2}:\d{2}(?::\d{2})?(?:\s*[–—~\-]\s*\d{1,2}:\d{2}(?::\d{2})?)?\]\s*"#,
                                      with: "$1", options: .regularExpression))
    }
}
