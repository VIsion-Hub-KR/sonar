import AppKit
import SwiftUI
import CoreImage.CIFilterBuiltins

extension G2Frame {
    static func recording(_ session: LectureSession, active: Bool, contextKey: String) -> G2Frame {
        guard active, session.closedAt == nil, session.audioImport == nil else { return .idle }
        func clean(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let questions = session.recommendations(contextKey: contextKey)
            .filter { !$0.asked && !$0.hasAnswer && !$0.isRejected && $0.resolvedAt == nil &&
                $0.contextKey == contextKey && !clean($0.question).isEmpty }
            .sorted { ($0.number ?? 0) > ($1.number ?? 0) }.prefix(10)
        let items = questions.map { question -> Item in
            let trigger = QuestionPipeline.trigger(for: question, session: session)
            let text = clean(trigger?.text ?? "")
            let refs = trigger?.excerpts ?? []
            let kind = refs.allSatisfy(\.screen) ? "screen" : refs.contains(where: \.screen) ? "mixed" : "speech"
            return Item(n: question.number ?? 0, text: clean(question.question),
                        kind: text.isEmpty ? nil : kind, context: text.isEmpty ? nil : text)
        }
        return G2Frame(state: items.isEmpty ? "waiting" : "live", items: items)
    }
}

@MainActor final class EvenG2Panel: NSObject, ObservableObject, NSWindowDelegate {
    private weak var model: LectureModel?
    private var panel: NSPanel?
    private var server: EvenG2Server?
    private var timer: Timer?
    private var sessionID: String?
    private var link: String?
    private var copyRevision: Int?
    @Published private(set) var qr: NSImage?
    @Published private(set) var status = "연결 준비 중"
    @Published private(set) var addresses = [G2Address]()
    @Published private(set) var address: G2Address?
    @Published private(set) var live = false
    @Published private(set) var copied = false
    @Published private(set) var frame = G2Frame.demo

    func show(_ model: LectureModel) {
        self.model = model
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable],
                             backing: .buffered, defer: false)
        window.title = "Sonar · Even G2"
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.level = .floating
        window.sharingType = .none
        window.delegate = self
        let view = NSHostingView(rootView: EvenG2View(link: self))
        window.contentView = view
        window.setContentSize(view.fittingSize)
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        if let area = screen?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.midX-window.frame.width/2,y: area.midY-window.frame.height/2))
        } else { window.center() }
        panel = window
        window.makeKeyAndOrderFront(nil)
        connect()
    }
    func windowWillClose(_ notification: Notification) {
        stop()
        panel = nil
    }
    func stop() {
        timer?.invalidate()
        timer = nil
        server?.stop()
        server = nil
        clearCopy()
        qr = nil
        link = nil
        sessionID = nil
        live = false
        frame = .demo
    }
    static func qrImage(_ message: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(message.utf8)
        filter.correctionLevel = "M"
        // Rasterize before handing off to SwiftUI, including on fractional-scale displays.
        guard let pixels = filter.outputImage?.samplingNearest().transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(pixels, from: pixels.extent) else { return nil }
        return NSImage(cgImage: cg, size: pixels.extent.size)
    }
    func connect(_ preferred: G2Address? = nil) {
        stop()
        addresses = G2Address.available()
        address = preferred.flatMap { addresses.contains($0) ? $0 : nil } ?? addresses.first
        guard let address else { status = "Wi-Fi 연결을 확인하고 다시 시도하세요."; return }
        guard let file = Bundle.main.url(forResource: "even-g2", withExtension: "html"),
              let html = try? Data(contentsOf: file) else { status = "연결 화면 파일이 없습니다."; return }
        status = "연결 준비 중"
        do {
            let service = try EvenG2Server(host: address.host, page: html)
            server = service
            service.onError = { [weak self] in
                self?.stop()
                self?.status = "연결 실패 · 네트워크와 로컬 네트워크 권한을 확인하세요."
            }
            service.onReady = { [weak self] url in
                guard let self else { return }
                guard let image = Self.qrImage(url) else {
                    self.stop(); self.status = "QR 생성 실패"; return
                }
                self.qr = image
                self.link = url
                self.refresh()
            }
            service.start()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } catch { status = "연결 서버를 시작할 수 없습니다." }
    }
    func toggle() {
        live.toggle()
        sessionID = live ? model?.session.id : nil
        refresh()
    }
    private func refresh() {
        guard let server, let model, qr != nil else { return }
        // Do not share another recording through a link from a past session.
        if live && (sessionID != model.session.id || model.session.closedAt != nil) {
            stop()
            status = "기록 변경으로 연결을 종료했습니다."
            return
        }
        let current = live ? G2Frame.recording(model.session, active: model.captureActive, contextKey: model.questionContextKey) : .demo
        if current != frame { frame = current; server.frame = current }
        let online = server.lastSeen.map { Date().timeIntervalSince($0) < 5 } ?? false
        let next = online ? (server.rendered ? (server.hidden ? "G2 질문 숨김" : "G2 화면 요청 성공") : server.bridge ? "G2 응답 대기" : "휴대폰 연결됨")
            : server.lastSeen == nil ? "QR 스캔 대기" : "휴대폰 연결 끊김"
        if status != next { status = next }
    }
    func copyURL() {
        guard let link else { return }
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(link, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        board.clearContents()
        guard board.writeObjects([item]) else { return }
        let count = board.changeCount
        copyRevision = count
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now()+60) { [weak self] in
            if self?.copyRevision == count { self?.clearCopy() }
        }
    }
    private func clearCopy() {
        if copyRevision == NSPasteboard.general.changeCount { NSPasteboard.general.clearContents() }
        copyRevision = nil
        copied = false
    }
}

struct EvenG2View: View {
    @ObservedObject var link: EvenG2Panel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Even G2", systemImage: "eyeglasses").font(.title2.bold())
                Spacer()
                Text(link.status).foregroundStyle(.secondary)
            }
            HStack(alignment: .center, spacing: 22) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14).fill(Color.white)
                    if let qr = link.qr {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 196, height: 196)
                            .accessibilityLabel("Even G2 연결 QR 코드")
                    } else { Image(systemName: "qrcode").font(.largeTitle).foregroundStyle(.gray) }
                }.frame(width: 236, height: 236)
                VStack(alignment: .leading, spacing: 13) {
                    Text("휴대폰 연결").font(.headline)
                    Text("1. Mac과 휴대폰을 같은 네트워크에 연결하세요.")
                    Text("2. Even 앱의 개발자 허브에서 프로토타입 모드를 열고 QR을 스캔하세요.")
                    Text("3. 안경에 예시 질문이 보이면 실시간 질문을 시작하세요.")
                    Button(link.copied ? "주소 복사됨" : "연결 주소 복사") { link.copyURL() }.disabled(link.qr == nil)
                    Text("스캔이 어려우면 스캔 화면 아래에서 주소를 입력하세요.").font(.caption).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let address = link.address { Text(address.name + "  " + address.host).monospacedDigit() }
                Spacer()
                if link.addresses.count > 1 {
                    Menu("다른 주소") {
                        ForEach(link.addresses, id: \.self) { address in
                            Button(address.name + "  " + address.host) { link.connect(address) }
                        }
                    }.fixedSize().disabled(link.live)
                }
                Button("QR 다시 만들기") { link.connect(link.address) }.disabled(link.live)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(summary).font(.headline)
                    Text("최근 미답변 질문과 근거를 최대 10개까지 보냅니다.").font(.callout)
                }
                Spacer()
                Button(link.live ? "전송 중지" : "실시간 질문 시작") { link.toggle() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(link.qr == nil)
            }
            Text("신뢰하는 Wi-Fi에서만 사용하세요. QR과 연결 주소는 공유하지 마세요.\n반지를 두 번 탭하면 질문과 근거를 숨기거나 다시 표시합니다. 이 창을 닫으면 연결이 종료됩니다.").font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 604)
    }
    private var summary: String {
        switch link.frame.state {
        case "live": return "추천 질문 \(link.frame.items.count)개"
        case "waiting": return "새 추천 질문 대기 중"
        case "idle": return "녹음 대기 중"
        default: return "예시 질문"
        }
    }
}
