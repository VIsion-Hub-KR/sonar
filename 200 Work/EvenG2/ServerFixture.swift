import Foundation

// Only for npm test. Emit a short-lived loopback URL to the parent process's private pipe.
@main struct ServerFixture {
    @MainActor static func main() async throws {
        let page = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let server = try EvenG2Server(host: "127.0.0.1", page: page)
        server.frame = G2Frame(state: "live", items: (1...10).reversed().map { i in
            G2Frame.Item(n: i, text: "질문 \(i)번입니다.", kind: "speech", context: "연결된 강의 발언 \(i)번입니다.")
        })
        server.onReady = { print($0); fflush(stdout) }
        server.onError = { exit(2) }
        server.start()
        try await Task.sleep(for: .seconds(60))
        server.stop()
    }
}
