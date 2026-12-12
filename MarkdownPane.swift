import AppKit
import Combine
import JavaScriptCore
import SQLite3
import SwiftUI
import WebKit

// Copies render through markdown.html's own marked setup (<script id="markdown-setup">)
// in JavaScriptCore, so the pasted HTML and Notion blocks match what is shown.
@MainActor enum MarkdownHTML {
    private static let context: JSContext? = {
        guard let context = JSContext(),
              let library = Bundle.main.url(forResource: "marked.umd", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }),
              let page = Bundle.main.url(forResource: "markdown", withExtension: "html").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }),
              let start = page.range(of: "<script id=\"markdown-setup\">"),
              let end = page.range(of: "</script>", range: start.upperBound..<page.endIndex) else { return nil }
        context.evaluateScript(library); context.evaluateScript(String(page[start.upperBound..<end.lowerBound]))
        return context.exception == nil ? context : nil
    }()
    static func html(_ markdown: String, notionHeadings: Bool) -> String? {
        guard let value = context?.objectForKeyedSubscript("markdownHTML")?.call(withArguments: [markdown, notionHeadings]), value.isString else { return nil }
        return value.toString()
    }
    /// Notion's own block clipboard, so pasted headings carry only their block color.
    /// Notion reads it from Chromium's web custom data; nil (no Notion app) leaves HTML.
    static func notionBlocks(_ markdown: String) -> Data? {
        guard let ids = NotionLocal.ids,
              let value = context?.objectForKeyedSubscript("notionClipboard")?.call(withArguments: [markdown, ids.space, ids.user ?? NSNull()]), value.isString,
              let parts = value.toString().data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: String] }),
              let blocks = parts["blocks"], let source = parts["pageSource"] else { return nil }
        return chromiumCustomData([("text/_notion-blocks-v3-production", blocks), ("text/_notion-page-source-production", source)])
    }
    /// Pickle layout: u32 payload size, u32 entry count, then UTF-16 type/value strings,
    /// each as a u32 length followed by its code units padded to 4 bytes.
    static func chromiumCustomData(_ entries: [(String, String)]) -> Data {
        var body = Data()
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { body.append(contentsOf: $0) } }
        func append(_ string: String) {
            let units = Array(string.utf16); append(UInt32(units.count))
            units.forEach { unit in withUnsafeBytes(of: unit.littleEndian) { body.append(contentsOf: $0) } }
            body.append(Data(count: (4 - units.count * 2 % 4) % 4))
        }
        append(UInt32(entries.count)); entries.forEach { append($0.0); append($0.1) }
        var pickle = Data(); withUnsafeBytes(of: UInt32(body.count).littleEndian) { pickle.append(contentsOf: $0) }
        return pickle + body
    }
}

// Space and user of the latest edit in the Notion desktop app's local cache, read once.
enum NotionLocal {
    static let ids: (space: String, user: String?)? = {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Notion/notion.db").path
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard FileManager.default.fileExists(atPath: path), sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "select space_id, last_edited_by_id from block where last_edited_by_table='notion_user' order by last_edited_time desc limit 1", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let space = sqlite3_column_text(statement, 0) else { return nil }
        return (String(cString: space), sqlite3_column_text(statement, 1).map { String(cString: $0) })
    }()
}

// WebKit owns document layout inside a bounded native pane. Markdown height
// never participates in the surrounding SwiftUI window's geometry.
struct MarkdownPane: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    let markdown: String
    var documentID = ""
    var playback: LecturePlayback? = nil
    var sync: AudioSyncContext? = nil
    /// Final document: H2/H3/H4 carry Notion block-color classes (yellow/blue/gray).
    var notionHeadings = false
    var search: ContentSearch? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "lecturePlayback")
        if let script = Bundle.main.url(forResource: "content-search", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) {
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: .zero, configuration: config)
        web.pageZoom = Double(uiScale)
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        context.coordinator.search = search
        search?.attach(context.coordinator, documentID: documentID)
        web.setAccessibilityLabel("마크다운 요약")
        context.coordinator.pending = markdown
        context.coordinator.pendingID = documentID
        context.coordinator.notionHeadings = notionHeadings
        let html = (Bundle.main.url(forResource: "markdown", withExtension: "html")).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "<main id='note'></main>"
        let library = (Bundle.main.url(forResource: "marked.umd", withExtension: "js")).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        // Static trusted library. Markdown itself is passed as a structured
        // JavaScript argument and raw HTML/images are never executed/fetched.
        config.userContentController.addUserScript(WKUserScript(source: library, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.loadHTMLString(html, baseURL: nil)
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {
        if web.pageZoom != Double(uiScale) { web.pageZoom = Double(uiScale) }
        context.coordinator.pending = markdown
        context.coordinator.pendingID = documentID
        context.coordinator.notionHeadings = notionHeadings
        context.coordinator.search = search
        search?.attach(context.coordinator, documentID: documentID)
        context.coordinator.bind(playback, sync)
        context.coordinator.render(web)
    }
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.search?.detach(coordinator)
        coordinator.progress?.cancel(); coordinator.activation?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "lecturePlayback")
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, ContentSearchTarget {
        var search: ContentSearch?
        weak var web: WKWebView?
        var playback: LecturePlayback?
        var sync: AudioSyncContext?
        var progress: AnyCancellable?
        var activation: AnyCancellable?
        var blocks: [AudioDOMBlock] = []
        var ready = false
        var pending = ""
        var displayed: String?
        var pendingID = ""
        var displayedID: String?
        var notionHeadings = false
        func bind(_ playback: LecturePlayback?, _ sync: AudioSyncContext?) {
            self.sync = sync
            guard self.playback !== playback else { return }
            progress?.cancel(); activation?.cancel(); self.playback = playback
            guard let playback else { return }
            progress = playback.$position.combineLatest(playback.$engaged, playback.$followText).sink { [weak self] time, enabled, follow in self?.paintPlayback(time: time, enabled: enabled, follow: follow) }
            activation = playback.$engaged.removeDuplicates().sink { [weak self] _ in Task { @MainActor in self?.resolveAudio() } }
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["document_id"] as? String == displayedID else { return }
            if body["type"] as? String == "blocks", let rows = body["blocks"] as? [[String: Any]] {
                blocks = rows.compactMap { row in
                    guard let index = row["index"] as? Int, let text = row["text"] as? String else { return nil }
                    return AudioDOMBlock(index: index, text: text)
                }
                resolveAudio(); paintPlayback()
            } else if body["type"] as? String == "seek", let time = body["time"] as? Double {
                playback?.seek(time, play: true)
            }
        }
        func resolveAudio() {
            guard let playback, let sync, playback.recordID == sync.session.id, !blocks.isEmpty else { return }
            let id = displayedID
            playback.alignment.update(blocks: blocks, context: sync, enabled: playback.engaged) { [weak self] map in
                guard let self, self.displayedID == id, let web = self.web,
                      let data = try? JSONEncoder().encode(map), let object = try? JSONSerialization.jsonObject(with: data) else { return }
                web.callAsyncJavaScript("window.setAudioLinks(links); return true;", arguments: ["links": object], in: nil, in: .page) { _ in self.paintPlayback() }
            }
        }
        func paintPlayback(time: Double? = nil, enabled: Bool? = nil, follow: Bool? = nil) {
            guard ready, let playback, let web else { return }
            web.callAsyncJavaScript("window.updateAudioPlayback(time, enabled, follow); return true;",
                arguments: ["time": time ?? playback.position, "enabled": enabled ?? playback.engaged, "follow": follow ?? playback.followText], in: nil, in: .page) { _ in }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true; render(webView)
        }
        func render(_ web: WKWebView) {
            guard ready, displayed != pending || displayedID != pendingID else { return }
            let reset = displayedID != pendingID
            if reset { blocks = [] }
            let value = pending; displayed = value; displayedID = pendingID
            web.callAsyncJavaScript("window.renderMarkdown(markdown, reset, notionHeadings); window.prepareAudioBlocks(documentID); return true;", arguments: ["markdown": value, "reset": reset, "notionHeadings": notionHeadings, "documentID": pendingID], in: nil, in: .page) { [weak self] result in
                guard let self else { return }
                if case .failure = result { self.displayed = nil }
                self.setSearchActive(self.search?.isVisible == true)
                self.search?.contentChanged(self)
            }
        }
        func searchText() async throws -> String {
            guard ready, let web else { return "" }
            return try await web.callAsyncJavaScript("return window.lectureFindSnapshot ? lectureFindSnapshot() : '';", arguments: [:], in: nil, contentWorld: .page) as? String ?? ""
        }
        func paintSearch(_ matches: [NSRange], active: Int, reveal: Bool) async throws {
            guard ready, let web else { return }
            let values = matches.map { ["location": $0.location, "length": $0.length] }
            _ = try await web.callAsyncJavaScript("if(window.lectureFindPaint) lectureFindPaint(matches,active,reveal); return true;", arguments: ["matches": values, "active": active, "reveal": reveal], in: nil, contentWorld: .page)
        }
        func setSearchActive(_ active: Bool) {
            guard ready, let web else { return }
            web.callAsyncJavaScript("window.lectureFindIsOpen = active; if(!active && window.lectureFindClear) lectureFindClear(); return true;", arguments: ["active": active], in: nil, in: .page) { _ in }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if action.navigationType == .linkActivated {
                if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
            } else { decisionHandler(url.absoluteString == "about:blank" ? .allow : .cancel) }
        }
    }
}

// One bounded WebKit pane owns the entire conversation. Per-message WebViews
// and document-height bindings would reintroduce expensive SwiftUI layout.
struct ChatPane: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    let messages: [ConversationMessage]
    let onCopy: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "lectureChat")
        let web = WKWebView(frame: .zero, configuration: config)
        web.pageZoom = Double(uiScale)
        web.navigationDelegate = context.coordinator; web.setAccessibilityLabel("AI 대화 마크다운 뷰어")
        context.coordinator.web = web
        let html = Bundle.main.url(forResource: "markdown", withExtension: "html").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let library = Bundle.main.url(forResource: "marked.umd", withExtension: "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        config.userContentController.addUserScript(WKUserScript(source: library, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.loadHTMLString(html, baseURL: nil); return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {
        if web.pageZoom != Double(uiScale) { web.pageZoom = Double(uiScale) }
        context.coordinator.parent = self; context.coordinator.schedule()
    }
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.scheduled?.cancel(); web.configuration.userContentController.removeScriptMessageHandler(forName: "lectureChat")
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: ChatPane
        weak var web: WKWebView?
        var ready = false, rendering = false
        var displayed: [ConversationMessage]?
        var scheduled: DispatchWorkItem?
        init(_ parent: ChatPane) { self.parent = parent }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready = true; render() }
        func schedule() {
            guard ready, displayed != parent.messages, scheduled == nil, !rendering else { return }
            let work = DispatchWorkItem { [weak self] in self?.scheduled = nil; self?.render() }
            scheduled = work; DispatchQueue.main.asyncAfter(deadline: .now()+0.25, execute: work)
        }
        func render() {
            guard ready, !rendering, let web, displayed != parent.messages else { return }
            let snapshot = parent.messages
            let rows: [[String: Any]] = snapshot.map { message in
                ["id": message.id, "role": message.role, "text": message.text, "failed": message.failed,
                 "label": message.role == "user" ? "나" : (message.provider == "claude" ? "Claude Code" : "Codex") + (message.model.map { " · " + $0 } ?? "")]
            }
            rendering = true
            web.callAsyncJavaScript("window.renderConversation(messages); return true;", arguments: ["messages": rows], in: nil, in: .page) { [weak self] result in
                guard let self else { return }; self.rendering = false
                if case .success = result { self.displayed = snapshot }
                self.schedule()
            }
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let id = message.body as? String, let row = parent.messages.first(where: { $0.id == id }) else { return }
            parent.onCopy(row.text)
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if action.navigationType == .linkActivated {
                if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
            } else { decisionHandler(url.absoluteString == "about:blank" ? .allow : .cancel) }
        }
    }
}

@MainActor final class RichEditorBridge {
    weak var web: WKWebView?
    func markdown(fallback: String) async -> String {
        guard let web else { return fallback }
        return (try? await web.callAsyncJavaScript("return window.lectureEditor ? window.lectureEditor.getMarkdown() : null;", arguments: [:], in: nil, contentWorld: .page)) as? String ?? fallback
    }
}

struct RichTextEditor: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    @Binding var text: String
    let bridge: RichEditorBridge
    var search: ContentSearch? = nil
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "lectureEditor")
        if let script = Bundle.main.url(forResource: "content-search", withExtension: "js").flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) {
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: .zero, configuration: config)
        web.pageZoom = Double(uiScale)
        web.navigationDelegate = context.coordinator; web.setAccessibilityLabel("강의 문서 편집기")
        context.coordinator.initial = text; bridge.web = web
        context.coordinator.searchBridge.web = web
        context.coordinator.searchBridge.search = search
        search?.attach(context.coordinator.searchBridge, documentID: "editor")
        let url = Bundle.main.url(forResource: "editor", withExtension: "html")!
        web.loadHTMLString((try? String(contentsOf: url, encoding: .utf8)) ?? "", baseURL: nil)
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {
        if web.pageZoom != Double(uiScale) { web.pageZoom = Double(uiScale) }
        context.coordinator.parent = self
        context.coordinator.searchBridge.search = search
        search?.attach(context.coordinator.searchBridge, documentID: "editor")
    }
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.parent.search?.detach(coordinator.searchBridge)
        web.configuration.userContentController.removeScriptMessageHandler(forName: "lectureEditor")
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: RichTextEditor
        var initial = ""
        let searchBridge = MarkdownPane.Coordinator()
        init(_ parent: RichTextEditor) { self.parent = parent }
        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            web.callAsyncJavaScript("await window.createLectureEditor(markdown); return true;", arguments: ["markdown": initial], in: nil, in: .page) { [weak self] _ in
                guard let self else { return }
                self.searchBridge.ready = true
                self.searchBridge.setSearchActive(self.parent.search?.isVisible == true)
                self.parent.search?.contentChanged(self.searchBridge)
            }
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["kind"] as? String == "change", let markdown = body["markdown"] as? String else { return }
            parent.text = markdown
            parent.search?.contentChanged(searchBridge)
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
}
