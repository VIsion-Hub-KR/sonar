import SwiftUI
import WebKit

@MainActor final class PersonalNotesBridge {
    var web: WKWebView?
    var sessionID: String?
    var ready = false
    weak var coordinator: PersonalNotesPane.Coordinator?
    func snapshot() async -> [String: String]? {
        guard let web else { return nil }
        return try? await web.callAsyncJavaScript("return window.lectureNotes?.getAllMarkdown() ?? null;", arguments: [:], in: nil, contentWorld: .page) as? [String: String]
    }
}

// One bounded WebView, with independently editable Markdown blocks inside it.
struct PersonalNotesPane: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    let sessionID: String
    let notes: [PersonalNote]
    let focusID: String?
    let bridge: PersonalNotesBridge
    let onChange: (String, String) -> Void
    let onAdd: (Bool) -> Void
    let onSource: (String) -> Void
    let onDelete: (String, String) -> Void
    let onRestore: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    // Keep the same editor alive when moving between the sidebar and panel.
    // A second editor/snapshot could overwrite newer text and lose Undo history.
    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        bridge.coordinator?.active = false
        let web: WKWebView
        if bridge.sessionID == sessionID, let cached = bridge.web {
            web = cached
        } else {
            bridge.web?.configuration.userContentController.removeScriptMessageHandler(forName: "lectureEditor")
            bridge.web?.navigationDelegate = nil
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            web = WKWebView(frame: .zero, configuration: config)
            web.setAccessibilityLabel("타임스탬프 개인 메모 · 마크다운 편집")
            bridge.web = web; bridge.sessionID = sessionID; bridge.ready = false
        }
        web.configuration.userContentController.removeScriptMessageHandler(forName: "lectureEditor")
        web.configuration.userContentController.add(context.coordinator, name: "lectureEditor")
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web; context.coordinator.ready = bridge.ready
        bridge.coordinator = context.coordinator
        web.removeFromSuperview(); web.frame = host.bounds
        web.autoresizingMask = [.width, .height]; host.addSubview(web)
        web.pageZoom = Double(uiScale)
        if !bridge.ready, !web.isLoading {
            let html = Bundle.main.url(forResource: "editor", withExtension: "html")!
            web.loadHTMLString((try? String(contentsOf: html, encoding: .utf8)) ?? "", baseURL: nil)
        }
        context.coordinator.render()
        return host
    }
    func updateNSView(_ host: NSView, context: Context) {
        context.coordinator.parent = self
        guard let web = context.coordinator.web else { return }
        if web.pageZoom != Double(uiScale) { web.pageZoom = Double(uiScale) }
        context.coordinator.render()
    }
    static func dismantleNSView(_ host: NSView, coordinator: Coordinator) {
        coordinator.active = false
        guard let web = coordinator.web else { return }
        // A new host may already have adopted the view. Do not detach its handler.
        if coordinator.parent.bridge.coordinator === coordinator {
            web.configuration.userContentController.removeScriptMessageHandler(forName: "lectureEditor")
            web.navigationDelegate = nil
            coordinator.parent.bridge.coordinator = nil
        }
        if web.superview === host { web.removeFromSuperview() }
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        struct Row: Equatable {
            var id: String; var time: String; var text: String
            init(_ note: PersonalNote) { id = note.id; time = timeLabel(note.elapsed); text = note.text }
            var payload: [String: Any] { ["id": id, "time": time, "text": text] }
        }
        var parent: PersonalNotesPane
        weak var web: WKWebView?
        var active = true
        var ready = false, rendering = false
        var displayed: [Row]?
        var displayedFocus: String?
        init(_ parent: PersonalNotesPane) { self.parent = parent }
        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) { ready = true; parent.bridge.ready = true; render() }
        func render() {
            let snapshot = parent.notes.map(Row.init), focus = parent.focusID
            // Existing editor text is authoritative. Echoing its own draft
            // back to JavaScript only adds cross-process work (and can loop
            // while SwiftUI still holds an older parent snapshot).
            let sameStructure = displayed.map { previous in
                previous.count == snapshot.count && zip(previous,snapshot).allSatisfy { $0.id == $1.id && $0.time == $1.time }
            } ?? false
            guard active, ready, !rendering, let web, !sameStructure || displayedFocus != focus else { return }
            let rows = snapshot.map(\.payload)
            rendering = true
            web.callAsyncJavaScript("return await window.syncPersonalNotes(notes, focusID);", arguments: ["notes": rows, "focusID": focus.map { $0 as Any } ?? NSNull()], in: nil, in: .page) { [weak self] result in
                guard let self else { return }; self.rendering = false
                if case .success = result {
                    self.displayed = snapshot
                    self.displayedFocus = focus; self.render()
                }
            }
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
            if kind == "note-add" { parent.onAdd(body["shortcut"] as? Bool ?? false); return }
            if kind == "note-restore", let id = body["id"] as? String { parent.onRestore(id); return }
            guard let id = body["id"] as? String, parent.notes.contains(where: { $0.id == id }) else { return }
            if kind == "note-change", let markdown = body["markdown"] as? String {
                parent.onChange(id, markdown)
            }
            if kind == "note-source" { parent.onSource(id) }
            if kind == "note-delete", let markdown = body["markdown"] as? String { parent.onDelete(id, markdown) }
        }
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
}
