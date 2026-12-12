import AppKit
import SwiftUI
import ScreenCaptureKit

struct ScreenPreviewTarget: Equatable {
    let displayID: CGDirectDisplayID
    let label: String
    let width: Int
    let height: Int
}

@MainActor final class ScreenHoverPreviewState: ObservableObject {
    typealias Loader = (ScreenPreviewTarget) async throws -> NSImage
    @Published private(set) var image: NSImage?
    @Published private(set) var target: ScreenPreviewTarget?
    @Published private(set) var message = ""
    @Published var captureEnabled = true
    @Published var captureActive = false
    private let loader: Loader
    private var request = UUID()
    private var task: Task<Void, Never>?

    init(loader: @escaping Loader = ScreenHoverPreviewState.capture) { self.loader = loader }

    func load(_ target: ScreenPreviewTarget?) {
        clear()
        self.target = target
        guard let target else { message = "설정에서 캡처할 모니터를 선택해 주세요"; return }
        message = "화면을 가져오고 있습니다"
        let token = request
        task = Task { [weak self, loader] in
            do {
                let image = try await loader(target)
                guard let self, self.request == token, !Task.isCancelled else { return }
                self.image = image; self.message = "현재 화면 미리보기"
            } catch {
                guard let self, self.request == token, !Task.isCancelled else { return }
                self.message = error.localizedDescription
            }
        }
    }

    func clear() {
        request = UUID(); task?.cancel(); task = nil
        image = nil; target = nil; message = ""
    }

    // One memory-only image. This never attaches to DirectCapture or writes a Run.
    static func capture(_ target: ScreenPreviewTarget) async throws -> NSImage {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "ScreenPreview", code: 1, userInfo: [NSLocalizedDescriptionKey: "화면 미리보기에 화면 기록 권한이 필요합니다. 설정에서 권한을 확인해 주세요."])
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            throw NSError(domain: "ScreenPreview", code: 2, userInfo: [NSLocalizedDescriptionKey: "선택한 모니터가 연결되어 있지 않습니다"])
        }
        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 720
        config.height = max(2, Int(720 * Double(target.height) / Double(max(1, target.width))))
        config.showsCursor = false; config.capturesAudio = false; config.captureMicrophone = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

private struct ScreenHoverPreviewCard: View {
    @ObservedObject var state: ScreenHoverPreviewState
    let scale: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            Text(state.target?.label ?? "화면 미리보기").font(.system(size: 12 * scale, weight: .semibold)).lineLimit(1)
            ZStack {
                Color.black.opacity(0.85)
                if let image = state.image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .accessibilityLabel("선택한 모니터의 현재 화면 이미지")
                } else {
                    VStack(spacing: 8) {
                        if state.message == "화면을 가져오고 있습니다" { ProgressView().controlSize(.small) }
                        Text(state.message).font(.system(size: 12 * scale)).multilineTextAlignment(.center).foregroundStyle(.white).padding(12)
                    }
                }
            }.frame(height: 184 * scale).clipShape(RoundedRectangle(cornerRadius: 6 * scale))
            Text(state.captureEnabled ? (state.captureActive ? "화면 캡처 켜짐 · 클릭하면 끕니다" : "녹음 대기 · 캡처할 화면입니다") : "화면 캡처 꺼짐 · 미리보기는 저장하지 않습니다")
                .font(.system(size: 11 * scale)).foregroundStyle(.secondary).lineLimit(2)
        }.padding(12 * scale).frame(width: 340 * scale, height: 252 * scale)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10 * scale))
            .overlay(RoundedRectangle(cornerRadius: 10 * scale).stroke(.gray.opacity(0.25)))
    }
}

private final class ScreenPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// A background tracking view leaves the SwiftUI button's click and menu intact.
@MainActor final class ScreenHoverAnchor: NSView {
    let state: ScreenHoverPreviewState
    private var target: ScreenPreviewTarget?
    private var scale: CGFloat = 1
    private var hovered = false
    private var showTask: Task<Void, Never>?
    private var panel: NSPanel?
    private var tracking: NSTrackingArea?
    private var resignObserver: NSObjectProtocol?
    var previewVisible: Bool { panel?.isVisible == true }

    init(state: ScreenHoverPreviewState? = nil) {
        self.state = state ?? ScreenHoverPreviewState(); super.init(frame: .zero)
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.closePreview() }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { closePreview() } }
    func configure(target: ScreenPreviewTarget?, captureEnabled: Bool, captureActive: Bool, scale: CGFloat) {
        let changed = self.target != target
        self.target = target; self.scale = min(1.4, max(0.8, scale))
        state.captureEnabled = captureEnabled; state.captureActive = captureActive
        if changed && previewVisible { state.load(target) }
    }
    override func mouseEntered(with event: NSEvent) {
        hovered = true; showTask?.cancel()
        showTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
            guard let self, self.hovered, !Task.isCancelled, let window = self.window else { return }
            self.state.load(self.target)
            let size = NSSize(width: 340 * self.scale, height: 252 * self.scale)
            let preview = self.panel ?? ScreenPreviewPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            preview.isReleasedWhenClosed = false; preview.isOpaque = false; preview.backgroundColor = .clear
            preview.hasShadow = true; preview.ignoresMouseEvents = true; preview.level = .popUpMenu
            preview.collectionBehavior = [.transient, .ignoresCycle]; preview.hidesOnDeactivate = true
            preview.contentView = NSHostingView(rootView: ScreenHoverPreviewCard(state: self.state, scale: self.scale))
            let anchor = window.convertToScreen(self.convert(self.bounds, to: nil))
            let visible = window.screen?.visibleFrame ?? NSRect(origin: anchor.origin, size: size)
            let x = min(max(visible.minX + 6, anchor.midX - size.width / 2), visible.maxX - size.width - 6)
            let y = anchor.maxY + 8 + size.height <= visible.maxY ? anchor.maxY + 8 : max(visible.minY + 6, anchor.minY - size.height - 8)
            preview.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: false)
            window.addChildWindow(preview, ordered: .above); preview.orderFrontRegardless(); self.panel = preview
        }
    }
    override func mouseExited(with event: NSEvent) { closePreview() }
    func closePreview() {
        hovered = false; showTask?.cancel(); showTask = nil
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        state.clear()
    }
    func shutdown() {
        closePreview()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver); self.resignObserver = nil }
        panel?.contentView = nil; panel = nil
    }
}

struct ScreenHoverPreview: NSViewRepresentable {
    let target: ScreenPreviewTarget?
    let captureEnabled: Bool
    let captureActive: Bool
    let scale: CGFloat
    func makeNSView(context: Context) -> ScreenHoverAnchor { ScreenHoverAnchor() }
    func updateNSView(_ view: ScreenHoverAnchor, context: Context) {
        view.configure(target: target, captureEnabled: captureEnabled, captureActive: captureActive, scale: scale)
    }
    static func dismantleNSView(_ view: ScreenHoverAnchor, coordinator: ()) { view.shutdown() }
}
