import CryptoKit
import Foundation
import Network
@testable import OSDropCore

/// A loopback HTTP server that can pause, stall or cut off a response.
final class UpdateServer: @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var interval: TimeInterval = 0
        var contentLength: Int?
        /// Keep the connection open without sending the rest.
        var stalls = false
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "osdrop.test.update-server")
    private var routes: [String: Reply] = [:]
    private var requested: [String] = []
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let value = listener.port?.rawValue, value > 0 else {
            throw POSIXError(.EADDRNOTAVAIL)
        }
        port = value
    }

    var requests: [String] { queue.sync { requested } }

    func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

    func route(_ path: String, _ reply: Reply) { queue.sync { routes[path] = reply } }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let path = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            self.requested.append(path)
            let reply = self.routes[path] ?? Reply(status: 404)
            var head = "HTTP/1.1 \(reply.status) Fixture\r\nConnection: close\r\n"
            if !reply.headers.keys.contains(where: { $0.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame }) {
                let length = reply.contentLength ?? reply.chunks.reduce(0) { $0 + $1.count }
                head += "Content-Length: \(length)\r\n"
            }
            for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
            connection.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { _ in
                self.send(reply.chunks[...], of: reply, on: connection)
            })
        }
    }

    private func send(_ chunks: ArraySlice<Data>, of reply: Reply, on connection: NWConnection) {
        guard let next = chunks.first else {
            if !reply.stalls {
                connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
            return
        }
        connection.send(content: next, completion: .contentProcessed { [queue] error in
            guard error == nil else { return }
            queue.asyncAfter(deadline: .now() + reply.interval) {
                self.send(chunks.dropFirst(), of: reply, on: connection)
            }
        })
    }
}

/// An installed 1.0.0 fixture and a server offering 2.0.0. Only `codesign` is faked.
final class UpdateFixture: @unchecked Sendable {
    static let team = "FIXTURE123"

    let root: URL
    let server: UpdateServer
    var installed: URL { root.appendingPathComponent("Applications/Dropmunk.app") }
    var work: URL { root.appendingPathComponent("work") }
    private(set) var archive = Data()

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("osdrop update \(UUID())")
        server = try UpdateServer()
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Self.writeApp(installed, version: "1.0.0")
        let source = root.appendingPathComponent("source/OS Drop.app")
        try Self.writeApp(source, version: "2.0.0")
        let file = root.appendingPathComponent("update.tar.gz")
        let tar = try AppUpdater.runProcess("/usr/bin/tar", arguments: [
            "--no-mac-metadata", "-czf", file.path, "-C", source.deletingLastPathComponent().path, source.lastPathComponent
        ])
        guard tar.status == 0 else { throw POSIXError(.EIO) }
        archive = try Data(contentsOf: file)
        serveArchive(.init(chunks: [archive]))
    }

    func remove() {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    static func writeApp(_ app: URL, version: String, bundleID: String = AppUpdater.expectedBundleID) throws {
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    func serveArchive(_ reply: UpdateServer.Reply, sha256: String? = nil) {
        let digest = sha256 ?? SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let manifest = UpdateManifest(version: "2.0.0", url: server.url("/update.tar.gz"), sha256: digest)
        server.route("/latest.json", .init(chunks: [try! JSONEncoder().encode(manifest)]))
        server.route("/update.tar.gz", reply)
    }

    func updater(
        team: (@Sendable (_ app: String) -> String)? = nil,
        configure: (inout AppUpdater.Environment) -> Void = { _ in }
    ) -> AppUpdater {
        var environment = AppUpdater.Environment()
        environment.temporaryDirectory = work
        environment.codesign = { arguments in
            let details = arguments.first == "-dvv" ? "TeamIdentifier=\(team?(arguments.last ?? "") ?? Self.team)\n" : ""
            return .init(status: 0, stdout: "", stderr: details, truncated: false)
        }
        configure(&environment)
        let executable = installed.appendingPathComponent("Contents/MacOS/OSDrop")
        let manifest = server.url("/latest.json")
        return AppUpdater(
            currentVersionProvider: { "1.0.0" },
            currentExecutableProvider: { executable },
            manifestURLProvider: { (manifest, true) },
            environment: environment
        )
    }

    func installedVersion() throws -> String? {
        let data = try Data(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))
        return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])?["CFBundleShortVersionString"]
    }

    /// Files left beside the installed app or in the updater's work folder.
    func leftovers() throws -> [String] {
        let fm = FileManager.default
        return try fm.contentsOfDirectory(atPath: work.path)
            + fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path).filter { $0 != "Dropmunk.app" }
    }
}
