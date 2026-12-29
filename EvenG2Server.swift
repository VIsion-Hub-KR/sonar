import Foundation
import Network
import CryptoKit
import SystemConfiguration

// A local, per-window endpoint. Never send session files, transcripts or credentials.
struct G2Frame: Codable, Equatable {
    struct Item: Codable, Equatable {
        let n: Int
        let text: String
        let kind: String?
        let context: String?
    }
    let state: String
    let items: [Item]
    static let demo = G2Frame(state: "demo", items: [
        Item(n: 1, text: "이 방법이 잘 통하지 않는 상황은 언제인가요?", kind: "speech",
             context: "반복 업무에 같은 절차를 적용하면 시간을 줄일 수 있습니다.")
    ])
    static let idle = G2Frame(state: "idle", items: [])
}

struct G2Address: Hashable {
    let name: String
    let host: String

    static func available() -> [G2Address] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        let wifi = Set((SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).compactMap { item -> String? in
            guard SCNetworkInterfaceGetInterfaceType(item) == kSCNetworkInterfaceTypeIEEE80211 else { return nil }
            return SCNetworkInterfaceGetBSDName(item) as String?
        })
        var results = [G2Address]()
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let row = ptr.pointee, name = String(cString: row.ifa_name)
            guard name.hasPrefix("en"), row.ifa_flags & UInt32(IFF_UP) != 0,
                  let addr = row.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(cString: buffer), octets = host.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4, octets[0] == 10 || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 172 && (16...31).contains(octets[1])) else { continue }
            results.append(G2Address(name: wifi.contains(name) ? "Wi-Fi" : name, host: host))
        }
        return results.sorted { ($0.name != "Wi-Fi" ? 1 : 0, $0.host) < ($1.name != "Wi-Fi" ? 1 : 0, $1.host) }
    }
}

@MainActor final class EvenG2Server {
    private struct Request: Decodable {
        let challenge: String
        let bridge, rendered, hidden: Bool
        let revision: String
    }
    private struct Response: Encodable {
        let challenge, revision, state: String
        let items: [G2Frame.Item]
    }
    private let key = SymmetricKey(size: .bits256)
    private let listener: NWListener
    private let host: String
    private let page: Data
    private var clients = [ObjectIdentifier: NWConnection]()
    private var origin = ""
    private var stopped = false
    private var revision = UUID().uuidString
    var frame = G2Frame.demo {
        didSet {
            if frame != oldValue { revision = UUID().uuidString; rendered = false }
        }
    }
    private(set) var lastSeen: Date?
    private(set) var bridge = false
    private(set) var rendered = false
    private(set) var hidden = false
    var onReady: ((String) -> Void)?
    var onError: (() -> Void)?

    init(host: String, page: Data) throws {
        self.host = host
        self.page = page
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port else { self.onError?(); return }
                    self.origin = "http://\(self.host):\(port.rawValue)"
                    let secret = self.key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
                    self.onReady?(self.origin + "/#" + secret)
                case .failed: self.onError?()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped, self.clients.count < 16 else { connection.cancel(); return }
                let id = ObjectIdentifier(connection)
                self.clients[id] = connection
                connection.start(queue: .main)
                self.receive(connection, Data())
                DispatchQueue.main.asyncAfter(deadline: .now()+5) { [weak self, weak connection] in
                    if let connection { self?.close(connection) }
                }
            }
        }
        listener.start(queue: .main)
    }
    private func close(_ connection: NWConnection) {
        clients.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }
    func stop() {
        stopped = true
        listener.cancel()
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
        onReady = nil
        onError = nil
    }
    private func receive(_ c: NWConnection, _ pending: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
            Task { @MainActor in
                guard let self, self.clients[ObjectIdentifier(c)] != nil else { return }
                guard error == nil, let chunk, !chunk.isEmpty else { self.close(c); return }
                let data = pending + chunk
                if data.count > 16384 { self.close(c); return }
                if !self.handle(c, data) {
                    if complete { self.close(c) } else { self.receive(c, data) }
                }
            }
        }
    }
    // One HTTP request per connection. No filesystem routes, CORS or streaming uploads.
    private func handle(_ c: NWConnection, _ data: Data) -> Bool {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
        var lines = String(decoding: data[..<separator.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        var headers = [String:String]()
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return reply(c, 400) }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { return reply(c, 400) }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 3, !origin.isEmpty, "http://" + (headers["host"] ?? "") == origin,
              (headers["origin"] ?? origin) == origin, headers["transfer-encoding"] == nil else { return reply(c, 403) }
        let method = parts[0], route = parts[1].split(separator: "?").first
        if (method == "GET" || method == "HEAD") && (route == "/" || route == "/index.html") {
            return reply(c, 200, "text/html; charset=utf-8", method == "GET" ? page : Data())
        }
        guard method == "POST", route == "/next" else { return reply(c, 404) }
        guard let count = Int(headers["content-length"] ?? ""), (28...512).contains(count) else { return reply(c, 400) }
        let body = data.suffix(from: separator.upperBound)
        if body.count < count { return false }
        guard body.count == count, let box = try? ChaChaPoly.SealedBox(combined: Data(body)),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: Data("sonar/request".utf8)),
              let request = try? JSONDecoder().decode(Request.self, from: plain),
              request.challenge.count == 32, request.challenge.allSatisfy({ $0.isHexDigit }) else { return reply(c, 403) }
        lastSeen = Date()
        bridge = request.bridge
        hidden = request.hidden
        rendered = bridge && request.rendered && request.revision == revision
        let response = Response(challenge: request.challenge, revision: revision, state: frame.state, items: frame.items)
        guard let encoded = try? JSONEncoder().encode(response),
              let sealed = try? ChaChaPoly.seal(encoded, using: key, authenticating: Data("sonar/response".utf8)) else { return reply(c, 500) }
        return reply(c, 200, "application/octet-stream", sealed.combined)
    }
    private func reply(_ c: NWConnection, _ status: Int, _ type: String = "text/plain", _ body: Data = Data()) -> Bool {
        let headers = [
            "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")", "Connection: close",
            "Content-Type: \(type)", "Content-Length: \(body.count)", "Cache-Control: no-store",
            "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'", "", ""
        ]
        c.send(content: Data(headers.joined(separator: "\r\n").utf8) + body, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(c) }
        })
        return true
    }
}
