import AppKit
import SwiftUI

// Partial speech revisions invalidate only their small native text viewport,
// never the notes editor, sidebar or long Markdown document.
@MainActor final class PartialDisplayState: ObservableObject {
    @Published var values: [String: String] = [:]
    var text: String { values.sorted { $0.key < $1.key }.map(\.value).filter { !$0.isEmpty }.joined(separator: "\n") }
}
struct LiveSpeechPreview: View {
    @ObservedObject var partials: PartialDisplayState
    let paragraphs: [Paragraph]
    @Binding var expanded: Bool
    var body: some View {
        let committed = paragraphs.suffix(2).map { String($0.effectiveText.suffix(2400)) }
        let text = (committed+[String(partials.text.suffix(2400))])
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
        LiveTranscriptPreview(text: text, expanded: $expanded)
    }
}
struct SpeechTranscriptPane: View {
    @ObservedObject var partials: PartialDisplayState
    let paragraphs: [Paragraph]
    let summaries: Bool
    let follow: Bool
    let emptyText: String
    let onEdit: (Paragraph) -> Void
    var search: ContentSearch? = nil
    var body: some View {
        TranscriptPane(paragraphs: paragraphs, partial: partials.text, summaries: summaries,
                       follow: follow, emptyText: emptyText, onEdit: onEdit, search: search)
    }
}

// A bounded native viewport: five 20 pt lines, without transcript controls or
// vertical insets consuming the first/last line. It never sizes the app window.
struct LiveTranscriptPreview: View {
    @Environment(\.lectureUIScale) private var uiScale
    let text: String
    @Binding var expanded: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 5*uiScale) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 5*uiScale) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9*uiScale, weight: .semibold))
                    Text("실시간 전사").font(.system(size: 11*uiScale, weight: .medium))
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(expanded ? "실시간 전사 접기" : "실시간 전사 펼치기")
                .help("최근 확정 전사와 현재 인식 중인 내용을 최대 5줄로 표시합니다.")
            if expanded { LiveTranscriptText(text: text).frame(height: 100*uiScale) }
        }
    }
}

struct LiveTranscriptText: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    let text: String
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TailScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.borderType = .noBorder; scroll.drawsBackground = false
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        view.isEditable = false; view.isSelectable = true
        view.isVerticallyResizable = false; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]; view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("실시간 전사 미리보기 · 최대 5줄")
        scroll.documentView = view
        context.coordinator.view = view
        context.coordinator.render(text, scale: uiScale)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.render(text, scale: uiScale) }
    final class TailScrollView: NSScrollView {
        override func layout() { super.layout(); showLatestLines() }
        func showLatestLines() {
            guard let text = documentView as? NSTextView, let container = text.textContainer,
                  let layout = text.layoutManager, contentSize.width > 0 else { return }
            let width = contentSize.width
            if text.frame.width != width { text.setFrameSize(NSSize(width: width, height: text.frame.height)) }
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let height = max(contentSize.height, ceil(layout.usedRect(for: container).height))
            if text.frame.height != height { text.setFrameSize(NSSize(width: width, height: height)) }
            let bottom = max(0, height-contentView.bounds.height)
            if abs(contentView.bounds.origin.y-bottom) > 0.5 {
                contentView.scroll(to: NSPoint(x: 0, y: bottom)); reflectScrolledClipView(contentView)
            }
        }
    }
    final class Coordinator {
        weak var view: NSTextView?
        var previous: String?
        var previousScale: CGFloat?
        func render(_ text: String, scale: CGFloat) {
            let latest = String(text.suffix(7200)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard latest != previous || scale != previousScale, let view else { return }
            previous = latest; previousScale = scale
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = 20*scale; style.maximumLineHeight = 20*scale
            view.textStorage?.setAttributedString(NSAttributedString(
                string: latest.isEmpty ? "말소리를 기다리고 있습니다." : latest,
                attributes: [.font: NSFont.systemFont(ofSize: 14*scale), .foregroundColor: latest.isEmpty ? NSColor.secondaryLabelColor : NSColor.labelColor, .paragraphStyle: style]))
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view else { return }
                (view.enclosingScrollView as? TailScrollView)?.showLatestLines()
            }
        }
    }
}

// Speech can emit many revisions of one word. Keep only the newest value;
// never enqueue one main-actor task per recognition result.
final class PartialMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func offer(_ id: String, _ text: String) {
        lock.lock(); defer { lock.unlock() }
        if text.isEmpty { values.removeValue(forKey: id) } else { values[id] = text }
    }
    func snapshot() -> [String: String] { lock.lock(); defer { lock.unlock() }; return values }
    func clear() { lock.lock(); values = [:]; lock.unlock() }
}

// NSTextView owns line wrapping and scroll geometry. Its height never feeds
// back into the SwiftUI window's size proposal as the transcript grows.
struct TranscriptPane: NSViewRepresentable {
    @Environment(\.lectureUIScale) var uiScale
    let paragraphs: [Paragraph]
    let partial: String
    let summaries: Bool
    let follow: Bool
    let emptyText: String
    let onEdit: (Paragraph) -> Void
    var search: ContentSearch? = nil
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.borderType = .noBorder; scroll.drawsBackground = false
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        text.isEditable = false; text.isSelectable = true; text.isRichText = true
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]; text.drawsBackground = false
        text.textContainerInset = NSSize(width: 16, height: 14)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        text.delegate = context.coordinator
        text.linkTextAttributes = [.foregroundColor: NSColor.systemTeal, .underlineStyle: NSUnderlineStyle.single.rawValue]
        text.setAccessibilityLabel("강의 기록과 실시간 전사")
        scroll.documentView = text
        context.coordinator.textView = text
        search?.attach(context.coordinator, documentID: "transcript")
        context.coordinator.render()
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let old = context.coordinator.parent
        context.coordinator.parent = self
        search?.attach(context.coordinator, documentID: "transcript")
        if old.paragraphs != paragraphs || old.partial != partial || old.summaries != summaries || old.emptyText != emptyText || old.uiScale != uiScale {
            context.coordinator.render()
        } else if follow && !old.follow { context.coordinator.scrollToEnd() }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.parent.search?.detach(coordinator)
    }
    final class Coordinator: NSObject, NSTextViewDelegate, ContentSearchTarget {
        var parent: TranscriptPane
        weak var textView: NSTextView?
        var expanded: Set<String> = []
        init(_ parent: TranscriptPane) { self.parent = parent }
        func render() {
            guard let textView else { return }
            textView.textContainerInset = NSSize(width: 16*parent.uiScale, height: 14*parent.uiScale)
            let output = NSMutableAttributedString(string: "")
            let style = NSMutableParagraphStyle(); style.lineSpacing = 5*parent.uiScale; style.paragraphSpacing = 9*parent.uiScale
            let normal: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14*parent.uiScale), .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
            func append(_ value: String, _ attributes: [NSAttributedString.Key: Any]? = nil) {
                output.append(NSAttributedString(string: value, attributes: attributes ?? normal))
            }
            for row in parent.paragraphs {
                append(timeLabel(row.start)+(row.draft ? "  · 확인할 초안" : "")+"   ", [.font: NSFont.monospacedDigitSystemFont(ofSize: 11*parent.uiScale, weight: .medium), .foregroundColor: NSColor.systemTeal])
                append("수정\n", [.font: NSFont.systemFont(ofSize: 11*parent.uiScale), .link: "lecture-edit:"+row.id])
                if parent.summaries && !row.bullets.isEmpty {
                    append(row.title+"\n", [.font: NSFont.boldSystemFont(ofSize: 17*parent.uiScale), .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
                    for line in row.bullets { append("• "+line+"\n") }
                    append(expanded.contains(row.id) ? "전사 원문 닫기\n" : "전사 원문 보기\n", [.font: NSFont.systemFont(ofSize: 11*parent.uiScale), .link: "lecture-original:"+row.id])
                    if expanded.contains(row.id) { append(row.effectiveText+"\n") }
                } else { append(row.effectiveText+"\n") }
                append("\n")
            }
            if !parent.partial.isEmpty {
                append("지금 인식 중\n", [.font: NSFont.systemFont(ofSize: 11*parent.uiScale, weight: .medium), .foregroundColor: NSColor.systemTeal])
                append(parent.partial+"\n", [.font: NSFont.systemFont(ofSize: 15*parent.uiScale), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
            }
            if output.length == 0 { append(parent.emptyText, [.font: NSFont.systemFont(ofSize: 15*parent.uiScale), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]) }
            textView.textStorage?.setAttributedString(output)
            parent.search?.contentChanged(self)
            if parent.follow && parent.search?.isVisible != true { scrollToEnd() }
        }
        func searchText() async throws -> String {
            guard !parent.paragraphs.isEmpty || !parent.partial.isEmpty else { return "" }
            return textView?.string ?? ""
        }
        func paintSearch(_ matches: [NSRange], active: Int, reveal: Bool) async throws {
            guard let text = textView, let layout = text.layoutManager else { return }
            let entire = NSRange(location: 0, length: text.string.utf16.count)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: entire)
            for (index, range) in matches.enumerated() where NSMaxRange(range) <= entire.length {
                layout.addTemporaryAttribute(.backgroundColor, value: index == active ? NSColor.systemOrange.withAlphaComponent(0.7) : NSColor.systemYellow.withAlphaComponent(0.4), forCharacterRange: range)
            }
            if reveal, matches.indices.contains(active) { text.scrollRangeToVisible(matches[active]) }
        }
        func setSearchActive(_ active: Bool) {
            if !active, let text = textView {
                text.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: text.string.utf16.count))
            }
        }
        func scrollToEnd() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.follow, self.parent.search?.isVisible != true, let text = self.textView else { return }
                text.scrollRangeToVisible(NSRange(location: text.string.utf16.count, length: 0))
            }
        }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let value = String(describing: link)
            if value.hasPrefix("lecture-edit:"), let row = parent.paragraphs.first(where: { $0.id == String(value.dropFirst(13)) }) { parent.onEdit(row); return true }
            if value.hasPrefix("lecture-original:") {
                let id = String(value.dropFirst(17))
                if !expanded.insert(id).inserted { expanded.remove(id) }
                render(); return true
            }
            return false
        }
    }
}
