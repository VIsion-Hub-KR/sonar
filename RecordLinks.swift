import AppKit
import SwiftUI

struct RecordLink: Equatable {
    static let scheme = "lecturehelper"
    static let port = 49387
    static let tabs = ["document", "summary", "record", "transcript"]
    let id: String
    let tab: String

    init?(id: String, tab: String = "document") {
        guard let uuid = UUID(uuidString: id), Self.tabs.contains(tab) else { return nil }
        self.id = uuid.uuidString; self.tab = tab
    }
    init?(url: URL) {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == Self.scheme, c.host == "record",
              c.user == nil, c.password == nil, c.port == nil, c.fragment == nil,
              c.path.split(separator: "/").count == 1,
              let id = c.path.split(separator: "/").first,
              c.queryItems?.allSatisfy({ $0.name == "view" }) ?? true,
              (c.queryItems?.count ?? 0) <= 1 else { return nil }
        self.init(id: String(id), tab: c.queryItems?.first?.value ?? "document")
    }
    var nativeURL: URL { URL(string: "\(Self.scheme)://record/\(id)?view=\(tab)")! }
    // An ordinary HTTP link works in Notion text and URL properties. launchd
    // starts the loopback-only receiver on demand, even when the app is closed.
    var webURL: URL { URL(string: "http://127.0.0.1:\(Self.port)/record/\(id)?view=\(tab)")! }
    func resolvedTab(in session: LectureSession) -> String {
        tab == "document" && session.document.isEmpty ? "summary" : tab
    }
    func needsSeparateWindow(currentID: String, captureActive: Bool, captureBusy: Bool) -> Bool {
        id != currentID && (captureActive || captureBusy)
    }
    // Local builds register the link receiver in install_app.py. A distributed
    // app has no installer, so it registers when a link is first copied.
    static func registerReceiver() {
        guard AppRuntime.distributed, let python = AppRuntime.python,
              Bundle.main.bundlePath == "/Applications/Sonar.app",
              let script = Bundle.main.url(forResource: "record_links", withExtension: "py") else { return }
        let process = Process()
        process.executableURL = python
        process.arguments = ["-E", "-s", "-B", script.path, "install"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try? process.run()
    }
    @discardableResult static func copy(session: LectureSession, tab: String = "document") -> Bool {
        guard let link = RecordLink(id: session.id, tab: tab) else { return false }
        registerReceiver()
        let htmlTitle = session.title.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let item = NSPasteboardItem()
        item.setString(link.webURL.absoluteString, forType: .string)
        item.setString(link.webURL.absoluteString, forType: .URL)
        item.setString("<a href=\"\(link.webURL.absoluteString)\">\(htmlTitle) · Sonar에서 열기</a>", forType: .html)
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([item])
            && NSPasteboard.general.string(forType: .string) == link.webURL.absoluteString
    }
}

// Kept outside LectureModel's publishers so copy feedback only redraws the
// small button and toast, not the transcript/editor and recommendation panes.
@MainActor final class CopyFeedback: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var recordID: String?
    @Published private(set) var success = false
    private var dismissal: Task<Void, Never>?

    func present(success: Bool, recordID: String) {
        dismissal?.cancel()
        self.success = success; self.recordID = recordID
        message = success ? "복사되었습니다" : "복사하지 못했습니다. 다시 시도해 주세요."
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.message = nil; self.recordID = nil
        }
    }
    func confirmed(_ id: String) -> Bool { message != nil && success && recordID == id }
}

struct RecordLinkCopyButton: View {
    let session: LectureSession
    let tab: String
    @ObservedObject var feedback: CopyFeedback
    var showTitle = false
    var body: some View {
        let confirmed = feedback.confirmed(session.id)
        Button {
            feedback.present(success: RecordLink.copy(session: session, tab: tab), recordID: session.id)
        } label: {
            if showTitle { Label(confirmed ? "복사됨" : "기록 링크 복사", systemImage: confirmed ? "checkmark" : "link") }
            else { Image(systemName: confirmed ? "checkmark" : "link").contentTransition(.symbolEffect(.replace)) }
        }
        .foregroundStyle(confirmed ? teal : ink)
        .help(confirmed ? "복사되었습니다" : "기록 링크 복사 · Notion에 붙여넣어 이 기록을 다시 엽니다")
        .accessibilityLabel("기록 링크 복사")
    }
}

struct CopyFeedbackToast: View {
    @ObservedObject var feedback: CopyFeedback
    var body: some View {
        Group {
            if let message = feedback.message {
                HStack(spacing: 8) {
                    Image(systemName: feedback.success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(feedback.success ? teal : .orange)
                    Text(message).font(.system(size: 13, weight: .medium))
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.black.opacity(0.07)))
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
            }
        }
        .animation(.easeOut(duration: 0.18), value: feedback.message)
        .allowsHitTesting(false)
    }
}

@MainActor extension LectureModel {
    func copyRecordLink(_ session: LectureSession, tab: String = "document") {
        copyFeedback.present(success: RecordLink.copy(session: session, tab: tab), recordID: session.id)
    }
    func receiveRecordURL(_ url: URL) {
        guard let link = RecordLink(url: url) else {
            recordLinkError = "올바른 기록 링크가 아닙니다. 앱에서 기록 링크를 다시 복사해 주세요."; return
        }
        Task { await openLinkedRecord(link) }
    }
    func openLinkedRecord(_ link: RecordLink) async {
        // A different linked record is shown in a separate read-only window.
        if link.id == session.id {
            returnToRecording()
            if noteEditing { await finishNoteEdit() }
            if !captureActive { recordLinkBrowsing = true }
            selectedTab = link.resolvedTab(in: session)
            activateMainRecordWindow()
            writeRecordLinkReceipt(link, separate: false)
            return
        }
        if !history.contains(where: { $0.session.id == link.id }) { loadHistory() }
        guard let entry = history.first(where: { $0.session.id == link.id }) else {
            recordLinkError = "이 Mac에서 해당 기록을 찾지 못했습니다. 삭제한 기록은 휴지통에서 복원한 뒤 다시 열어 주세요."
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
        if link.needsSeparateWindow(currentID: session.id, captureActive: captureActive, captureBusy: captureBusy) {
            if let window = linkedRecordWindows[link.id] { window.show(tab: link.resolvedTab(in: entry.session)) }
            else {
                let controller = LinkedRecordWindow(session: entry.session, tab: link.resolvedTab(in: entry.session)) { [weak self] in
                    self?.linkedRecordWindows.removeValue(forKey: link.id)
                }
                linkedRecordWindows[link.id] = controller; controller.showWindow(nil)
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            writeRecordLinkReceipt(link, separate: true, selected: link.resolvedTab(in: entry.session))
            return
        }
        await selectHistory(entry)
        recordLinkBrowsing = true
        selectedTab = link.resolvedTab(in: session)
        activateMainRecordWindow()
        writeRecordLinkReceipt(link, separate: false)
    }
    private func activateMainRecordWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) && !($0.delegate is LinkedRecordWindow) })?.makeKeyAndOrderFront(nil)
    }
    private func writeRecordLinkReceipt(_ link: RecordLink, separate: Bool, selected: String? = nil) {
        let receipt: [String: Any] = ["record_id": link.id, "requested_tab": link.tab,
            "selected_tab": selected ?? selectedTab, "separate_window": separate,
            "capture_preserved": captureActive, "at": Date().timeIntervalSince1970]
        try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            .write(to: project.appendingPathComponent("200 Work/record-link-last-open.json"), options: .atomic)
    }
}

@MainActor final class LinkedRecordWindow: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void
    private let session: LectureSession
    private var tab: String
    init(session: LectureSession, tab: String, onClose: @escaping () -> Void) {
        self.onClose = onClose; self.session = session; self.tab = tab
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = session.title + " · 기록 열람"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LinkedRecordView(session: session, tab: tab))
        super.init(window: window); window.delegate = self; window.center()
    }
    required init?(coder: NSCoder) { nil }
    func show(tab: String) {
        if tab != self.tab {
            self.tab = tab
            window?.contentView = NSHostingView(rootView: LinkedRecordView(session: session, tab: tab))
        }
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { onClose() }
}

struct LinkedRecordView: View {
    let session: LectureSession
    @State var tab: String
    var inline = false
    @StateObject private var copyFeedback = CopyFeedback()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title).font(.title3.bold())
                    Text(inline ? "읽기 전용 · 원래 기록에서 녹음이 계속됩니다" : "녹음은 기존 창에서 계속됩니다 · 이 창은 읽기 전용입니다").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                RecordLinkCopyButton(session: session, tab: tab, feedback: copyFeedback, showTitle: true)
            }
            SegmentedTabs(title: "보기", tags: ["document", "summary", "record", "transcript"], labels: ["최종 문서", "누적 요약", "실시간 기록", "전체 전사"],
                          selection: tab) { tab = $0 }.equatable()
            if tab == "transcript" {
                ScrollView { Text(session.transcript()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
            } else {
                MarkdownPane(markdown: tab == "document" ? session.finalDocumentMarkdown : tab == "summary" ? session.cumulativeMarkdown : session.recordMarkdown,
                             documentID: session.id+"-linked-"+tab, notionHeadings: tab == "document")
            }
        }.padding(16).frame(minWidth: inline ? 0 : 600, minHeight: inline ? 0 : 440).background(paper)
        .overlay(alignment: .bottom) { CopyFeedbackToast(feedback: copyFeedback) }
    }
}
