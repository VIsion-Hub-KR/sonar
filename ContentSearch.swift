import AppKit
import SwiftUI

// Both renderers search displayed text with NSString's UTF-16 coordinates.
enum ContentMatches {
    static func ranges(in text: String, query: String) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let source = text as NSString
        var result: [NSRange] = [], start = 0
        while start < source.length {
            let range = source.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: start, length: source.length-start))
            guard range.location != NSNotFound, range.length > 0 else { break }
            result.append(range); start = NSMaxRange(range)
        }
        return result
    }
}

@MainActor protocol ContentSearchTarget: AnyObject {
    func searchText() async throws -> String
    func paintSearch(_ matches: [NSRange], active: Int, reveal: Bool) async throws
    func setSearchActive(_ active: Bool)
}

@MainActor final class ContentSearch: NSObject, ObservableObject {
    @Published var isVisible = false
    @Published var query = "" { didSet { if oldValue != query { refresh(reveal: true, reset: true) } } }
    @Published private(set) var count = 0
    @Published private(set) var index = 0
    @Published private(set) var focusRequest = 0
    @Published private(set) var message = ""
    private(set) weak var target: (any ContentSearchTarget)?
    private var documentID = ""
    private var revision = UUID()
    private var task: Task<Void, Never>?
    private var matches: [NSRange] = []
    func attach(_ target: any ContentSearchTarget, documentID: String) {
        guard self.target !== target || self.documentID != documentID else { return }
        self.target?.setSearchActive(false)
        self.target = target; self.documentID = documentID
        target.setSearchActive(isVisible)
        refresh(reveal: isVisible, reset: true)
    }
    func detach(_ target: any ContentSearchTarget) {
        guard self.target === target else { return }
        clearTarget(deferred: true)
    }
    func resetTarget() { clearTarget(deferred: false) }
    private func clearTarget(deferred: Bool) {
        revision = UUID(); task?.cancel(); task = nil
        target?.setSearchActive(false); target = nil; documentID = ""
        matches = []
        if deferred {
            // NSViewRepresentable dismantling must not publish in a layout pass.
            let token = revision
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.count = 0; self.index = 0; self.message = ""
            }
        } else { count = 0; index = 0; message = "" }
    }
    func contentChanged(_ target: any ContentSearchTarget) {
        guard self.target === target else { return }
        refresh(reveal: false, reset: false)
    }
    func show() {
        isVisible = true; focusRequest += 1
        target?.setSearchActive(true); refresh(reveal: true, reset: false)
    }
    func close() {
        isVisible = false; revision = UUID(); task?.cancel(); task = nil
        target?.setSearchActive(false); matches = []; count = 0; index = 0; message = ""
    }
    func move(backwards: Bool = false) {
        guard isVisible else { show(); return }
        guard !matches.isEmpty else { return }
        index = (index + (backwards ? -1 : 1) + matches.count) % matches.count
        paint(reveal: true)
    }
    private func refresh(reveal: Bool, reset: Bool) {
        revision = UUID(); let token = revision; task?.cancel()
        guard isVisible else { return }
        if reset {
            matches = []
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.count = 0; self.index = 0; self.message = ""
            }
        }
        guard let target else { count = 0; matches = []; message = ""; return }
        let query = query, documentID = documentID
        task = Task { [weak self, weak target] in
            do {
                try await Task.sleep(for: .milliseconds(70))
                guard let self, let target, self.revision == token else { return }
                let text = try await target.searchText()
                let found = await Task.detached(priority: .userInitiated) { ContentMatches.ranges(in: text, query: query) }.value
                guard !Task.isCancelled, self.revision == token, self.target === target, self.documentID == documentID else { return }
                let oldRange = reset ? nil : self.matches.indices.contains(self.index) ? self.matches[self.index] : nil
                self.matches = found; self.count = found.count
                self.index = oldRange.flatMap { found.firstIndex(of: $0) } ?? 0; self.message = ""
                self.paint(reveal: reveal)
            } catch {
                guard let self, !Task.isCancelled, self.revision == token else { return }
                self.matches = []; self.count = 0; self.index = 0; self.message = "검색을 다시 시도해 주세요"
            }
        }
    }
    private func paint(reveal: Bool) {
        guard let target, isVisible else { return }
        let token = revision
        var shown = Array(matches.prefix(2000)), active = index
        if matches.indices.contains(index), index >= shown.count { shown.append(matches[index]); active = shown.count-1 }
        Task { [weak self, weak target] in
            guard let self, let target, self.revision == token, self.target === target, self.isVisible else { return }
            do { try await target.paintSearch(shown, active: active, reveal: reveal) }
            catch { if self.revision == token { self.message = "검색을 다시 시도해 주세요" } }
        }
    }
}

struct ContentSearchBar: View {
    @ObservedObject var search: ContentSearch
    @FocusState private var focused: Bool
    var body: some View {
        if search.isVisible {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("현재 화면에서 검색", text: $search.query)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .accessibilityLabel("본문 검색어")
                    .onKeyPress(.return, phases: .down) { press in search.move(backwards: press.modifiers.contains(.shift)); return .handled }
                    .onExitCommand { search.close() }
                Text(!search.message.isEmpty ? search.message : search.query.isEmpty ? "" : search.count == 0 ? "결과 없음" : "\(search.index+1) / \(search.count)")
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                Button { search.move(backwards: true) } label: { Image(systemName: "chevron.up") }
                    .help("이전 결과 · ⌘⇧G").accessibilityLabel("이전 검색 결과").disabled(search.count == 0)
                Button { search.move() } label: { Image(systemName: "chevron.down") }
                    .help("다음 결과 · ⌘G").accessibilityLabel("다음 검색 결과").disabled(search.count == 0)
                Button { search.close() } label: { Image(systemName: "xmark") }
                    .help("검색 닫기 · Esc").accessibilityLabel("본문 검색 닫기")
            }.buttonStyle(.borderless).padding(.vertical, 5).padding(.bottom, 4)
                .onAppear { focused = true }
                .onChange(of: search.focusRequest) { focused = true }
        }
    }
}


struct ContentSearchCommands: Commands {
    @ObservedObject var search: ContentSearch
    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Divider()
            Button("본문 검색…") { search.show() }.keyboardShortcut("f", modifiers: .command)
            Button("다음 검색 결과") { search.move() }.keyboardShortcut("g", modifiers: .command)
            Button("이전 검색 결과") { search.move(backwards: true) }.keyboardShortcut("g", modifiers: [.command, .shift])
        }
    }
}
