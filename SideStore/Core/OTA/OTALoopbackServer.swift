// Inspired by Feather's ServerInstaller+Compute and ServerInstaller+TLS (GPL-3.0,
// samara, Lakr Aream, 2024). This implementation uses Network.framework on loopback only.
import Foundation
import Network

struct OTAPackage: Sendable {
    let file: URL
    let bundleID: String
    let build: String
    let name: String

    func manifest(ipa: URL) throws -> Data {
        let metadata = ["kind": "software", "bundle-identifier": bundleID, "bundle-version": build, "title": name]
        let assets = [["kind": "software-package", "url": ipa.absoluteString]]
        return try PropertyListSerialization.data(fromPropertyList: [
            "items": [["assets": assets, "metadata": metadata] as [String: Any]]
        ], format: .xml, options: 0)
    }
}

struct OTARequest {
    let path: String
    let head: Bool
    let range: String?

    init?(_ header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[0] == "GET" || parts[0] == "HEAD" else { return nil }
        head = parts[0] == "HEAD"
        path = String(parts[1])
        range = lines.first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
    }

    func bytes(size: Int) -> Range<Int>? {
        guard let range else { return 0..<size }
        guard size > 0, range.hasPrefix("bytes=") else { return nil }
        let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let count = Int(parts[1]), count > 0 else { return nil }
            return max(0, size - count)..<size
        }
        guard let lower = Int(parts[0]), lower >= 0, lower < size else { return nil }
        if parts[1].isEmpty { return lower..<size }
        guard let upper = Int(parts[1]), upper >= lower else { return nil }
        return lower..<(min(upper, size - 1) + 1)
    }
}

final class OTALoopbackServer: @unchecked Sendable {
    enum Content {
        case certificate(OTAIdentity)
        case package(OTAPackage, SecIdentity)
    }

    struct Status {
        var manifestRequested = false
        var payloadStarted = false
        var delivered = false
        var failed = false
    }

    private let content: Content
    private let listener: NWListener
    private let token = "/" + UUID().uuidString
    // All mutable state and file reads are confined to this queue. One chunk per
    // connection is in flight, including when iOS resumes a large IPA with Range.
    private let queue = DispatchQueue(label: "io.sidestore.ota.server", qos: .userInitiated)
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var state = Status()
    private var sent = IndexSet()
    private var base: URL?
    var status: Status { queue.sync { state } }

    init(_ content: Content) throws {
        self.content = content
        let parameters: NWParameters
        switch content {
        case .certificate:
            // Bootstrap only serves a public CA profile. There is no IPA on this listener.
            parameters = .tcp
        case .package(_, let identity):
            let options = NWProtocolTLS.Options()
            guard let local = sec_identity_create(identity) else { throw OTAError.setup }
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            parameters = NWParameters(tls: options, tcp: NWProtocolTCP.Options())
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.connections.count < 12 else { connection.cancel(); return }
            self.connections[ObjectIdentifier(connection)] = connection
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        listener.stateUpdateHandler = { [weak self] change in
            guard let self else { return }
            switch change {
            case .ready:
                guard let port = self.listener.port else { self.state.failed = true; return }
                // Safari takes the bootstrap profile from 127.0.0.1. appstored only takes
                // manifests from a public name, which resolves back to this listener.
                let origin: String
                switch self.content {
                case .certificate: origin = "http://127.0.0.1"
                case .package: origin = "https://" + OTAIdentity.host
                }
                self.base = URL(string: "\(origin):\(port.rawValue)\(self.token)")
            case .failed, .cancelled: self.state.failed = true
            default: break
            }
        }
        listener.start(queue: queue)
        for _ in 0..<100 {
            if let base = queue.sync(execute: { self.base }) {
                switch content {
                case .certificate: return base.appendingPathExtension("mobileconfig")
                case .package: return base.appendingPathExtension("plist")
                }
            }
            if status.failed { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw OTAError.listener
    }

    func stop() {
        queue.sync {
            listener.cancel()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, end, error in
            guard let self else { connection.cancel(); return }
            guard error == nil, let data, !data.isEmpty, buffer.count + data.count <= 32768 else {
                self.close(connection)
                return
            }
            let bytes = buffer + data
            guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if end { self.close(connection) } else { self.receive(connection, buffer: bytes) }
                return
            }
            guard let request = OTARequest(String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)) else {
                self.close(connection)
                return
            }
            do { try self.reply(request, on: connection) }
            catch { self.state.failed = true; self.close(connection) }
        }
    }

    private func reply(_ request: OTARequest, on connection: NWConnection) throws {
        guard let base else { close(connection); return }
        switch content {
        case .certificate(let identity) where request.path == token + ".mobileconfig":
            let id = "io.sidestore.ota." + String(token.dropFirst())
            let profile: [String: Any] = [
                "PayloadType": "Configuration", "PayloadVersion": 1, "PayloadIdentifier": id,
                "PayloadUUID": UUID().uuidString, "PayloadDisplayName": identity.name,
                "PayloadContent": [[
                    "PayloadType": "com.apple.security.root", "PayloadVersion": 1,
                    "PayloadIdentifier": id + ".ca", "PayloadUUID": UUID().uuidString,
                    "PayloadDisplayName": identity.name, "PayloadContent": identity.root
                ] as [String: Any]]
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
            reply(data, mime: "application/x-apple-aspen-config", head: request.head, on: connection)
        case .package(let package, _) where request.path == token + ".plist":
            state.manifestRequested = true
            let data = try package.manifest(ipa: base.appendingPathExtension("ipa"))
            reply(data, mime: "text/xml", head: request.head, on: connection)
        case .package(let package, _) where request.path == token + ".ipa":
            let file = try FileHandle(forReadingFrom: package.file)
            let size = Int(try file.seekToEnd())
            guard let bytes = request.bytes(size: size) else {
                reply(Data(), status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n", on: connection)
                return
            }
            try file.seek(toOffset: UInt64(bytes.lowerBound))
            var header = request.range == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
            if request.range != nil {
                header += "Content-Range: bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(size)\r\n"
            }
            header += "Content-Type: application/octet-stream\r\nContent-Length: \(bytes.count)\r\n"
            header += "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            if !request.head { state.payloadStarted = true }
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                guard error == nil, !request.head else { self.close(connection); return }
                self.stream(file, remaining: bytes, size: size, on: connection)
            })
        default: reply(Data(), status: "404 Not Found", on: connection)
        }
    }

    private func reply(_ data: Data, mime: String = "text/plain", head: Bool = false,
                       status: String = "200 OK", extra: String = "", on connection: NWConnection) {
        let header = "HTTP/1.1 \(status)\r\n\(extra)Content-Type: \(mime)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        let response = Data(header.utf8) + (head ? Data() : data)
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.close(connection) })
    }

    private func stream(_ file: FileHandle, remaining: Range<Int>, size: Int, on connection: NWConnection) {
        guard let data = try? file.read(upToCount: min(256 * 1024, remaining.count)), !data.isEmpty else {
            close(connection)
            return
        }
        let end = remaining.lowerBound + data.count
        let last = end == remaining.upperBound
        connection.send(content: data, contentContext: last ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil else { self.close(connection); return }
            self.sent.insert(integersIn: remaining.lowerBound..<end)
            if self.sent.count == size { self.state.delivered = true }
            if last { self.close(connection) }
            else { self.stream(file, remaining: end..<remaining.upperBound, size: size, on: connection) }
        })
    }
}
