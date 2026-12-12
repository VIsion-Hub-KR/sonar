import AppKit
import SwiftUI

struct PersonalNotesSection: View, Equatable {
    let model: LectureModel
    let sessionID: String
    let notes: [PersonalNote]
    let focusID: String?
    init(model: LectureModel) {
        self.model = model; sessionID = model.session.id
        notes = model.session.activePersonalNotes; focusID = model.personalNoteFocusID
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.sessionID == rhs.sessionID && lhs.focusID == rhs.focusID
            && lhs.notes.count == rhs.notes.count
            && zip(lhs.notes, rhs.notes).allSatisfy { $0.id == $1.id && $0.elapsed == $1.elapsed }
    }
    @State private var editingNoteTimeID: String?
    @State private var noteTimeDraft = ""
    var body: some View {
        return PersonalNotesPane(sessionID: sessionID, notes: notes, focusID: focusID,
            bridge: model.personalNotesBridge,
            onChange: { model.setPersonalNote($0, text: $1, sessionID: sessionID) },
            onAdd: { model.addPersonalNote(shortcut: $0) },
            onSource: { id in
                guard let note = model.session.personalNotes?.first(where: { $0.id == id }) else { return }
                noteTimeDraft = timeLabel(note.elapsed); editingNoteTimeID = id
            },
            onDelete: { model.deletePersonalNote($0, text: $1, sessionID: sessionID) },
            onRestore: { model.restorePersonalNote($0, sessionID: sessionID) })
            .id(model.session.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            .popover(isPresented: Binding(get: { editingNoteTimeID != nil }, set: { if !$0 { editingNoteTimeID = nil } })) {
                if let note = model.session.personalNotes?.first(where: { $0.id == editingNoteTimeID }) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            TextField("분:초", text: $noteTimeDraft).frame(width: 90)
                            Button("적용") { model.setPersonalNoteTime(note.id, time: noteTimeDraft, sessionID: sessionID); editingNoteTimeID = nil }
                                .disabled(PersonalNote.parseTime(noteTimeDraft) == nil)
                        }
                        Text("연결된 전사").font(.headline)
                        let rows = model.session.paragraphs(near: note)
                        ScrollView {
                            Text(rows.isEmpty ? "이 시각의 전사가 확정되면 연결됩니다." : rows.map { "[\(timeLabel($0.start))] " + $0.effectiveText }.joined(separator: "\n\n"))
                                .font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 200)
                    }.padding(16).frame(width: 340)
                }
            }
    }
}

struct PersonalNotesActions: View {
    @ObservedObject var model: LectureModel
    var body: some View {
        if model.session.lastDeletedPersonalNote != nil {
            Button { model.restoreLastPersonalNote() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("메모 삭제 취소 · 편집기에서 ⌘Z").accessibilityLabel("메모 삭제 취소")
        }
        Button { model.addPersonalNote(shortcut: true) } label: { Image(systemName: "plus") }
            .keyboardShortcut(.return, modifiers: .command)
            .help("지금 시각에 새 메모 · ⌘Enter").accessibilityLabel("지금 시각에 새 메모")
    }
}

struct FloatingPersonalNotesView: View {
    @ObservedObject var model: LectureModel
    var scale: CGFloat { CGFloat(model.readingZoom) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10*scale) {
                VStack(alignment: .leading, spacing: 3*scale) {
                    Text("내 메모").font(.system(size: 14*scale, weight: .semibold))
                    Text(model.session.title).font(.system(size: 10*scale)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle(isOn: $model.personalNotesOnTop) {
                    Image(systemName: model.personalNotesOnTop ? "pin.fill" : "pin")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(model.personalNotesOnTop ? Color.red : Color.gray)
                }.toggleStyle(.button)
                    .help(model.personalNotesOnTop ? "항상 위에 고정됨 · 누르면 해제" : "항상 위에 고정")
                    .accessibilityLabel("메모 창 항상 위에")
                    .onChange(of: model.personalNotesOnTop) { model.updateWindowLevel() }
                PersonalNotesActions(model: model)
                Button { Task { await model.dockPersonalNotes() } } label: {
                    Label("앱 안에서 보기", systemImage: "rectangle.portrait.and.arrow.forward")
                }.disabled(model.movingPersonalNotes).accessibilityLabel("메모를 앱 안에서 보기")
            }.buttonStyle(.borderless).padding(12*scale)
            Divider()
            if model.personalNotesFloating { PersonalNotesSection(model: model).equatable() }
        }.environment(\.lectureUIScale, scale).foregroundStyle(ink).background(Color.white)
            .frame(minWidth: 320, minHeight: 240)
    }
}

// A key-capable utility window remains visible while another app is active;
// whether it floats above other apps is the user's pin choice.
final class PersonalNotesPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class PersonalNotesWindowController: NSObject, NSWindowDelegate {
    weak var model: LectureModel?
    private var panel: PersonalNotesPanel?
    private var closingForDocking = false
    init(model: LectureModel) { self.model = model }
    func show() {
        guard let model, model.personalNotesFloating else { return }
        if panel == nil {
            let window = PersonalNotesPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 620),
                styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            window.title = "내 메모 · Sonar"
            window.identifier = NSUserInterfaceItemIdentifier("LecturePersonalNotes")
            window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false
            window.isFloatingPanel = model.personalNotesOnTop; window.level = model.personalNotesOnTop ? .floating : .normal
            window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            window.minSize = NSSize(width: 340, height: 300)
            window.center(); window.setFrameAutosaveName("LecturePersonalNotes")
            window.delegate = self
            window.contentView = NSHostingView(rootView: FloatingPersonalNotesView(model: model))
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingForDocking { return true }
        Task { await model?.dockPersonalNotes() }
        return false
    }
    func closeForDocking() {
        closingForDocking = true; panel?.close(); closingForDocking = false
        // Release the host, retaining the editor itself in PersonalNotesBridge.
        panel?.contentView = nil; panel = nil
    }
}
