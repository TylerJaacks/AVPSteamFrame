import Foundation
import Network

/// Serves the viewer page over HTTP on `port` and the video/input WebSocket on
/// `port + 1`. Everything runs on the main queue.
final class Server {
    private final class Client {
        let conn: NWConnection
        var pending = 0
        var needsKey = true
        init(_ conn: NWConnection) { self.conn = conn }
    }

    private let port: UInt16
    private var http: NWListener?
    private var ws: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var config: String?

    var onMessage: (([String: Any]) -> Void)?
    var onKeyframeNeeded: (() -> Void)?
    var onViewersChanged: ((Int) -> Void)?

    init(port: UInt16) {
        self.port = port
    }

    func start() throws {
        let h = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        h.newConnectionHandler = { [weak self] c in self?.serveHTTP(c) }
        h.stateUpdateHandler = { state in
            if case .failed(let e) = state { print("HTTP listener failed: \(e)"); exit(1) }
        }
        h.start(queue: .main)
        http = h

        let params = NWParameters.tcp
        let opts = NWProtocolWebSocket.Options()
        opts.autoReplyPing = true
        opts.maximumMessageSize = 1 << 20
        params.defaultProtocolStack.applicationProtocols.insert(opts, at: 0)
        let w = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port + 1)!)
        w.newConnectionHandler = { [weak self] c in self?.accept(c) }
        w.stateUpdateHandler = { state in
            if case .failed(let e) = state { print("WebSocket listener failed: \(e)"); exit(1) }
        }
        w.start(queue: .main)
        ws = w
    }

    // MARK: Video out

    func setConfig(width: Int, height: Int, stereo: Bool) {
        let json = "{\"t\":\"config\",\"w\":\(width),\"h\":\(height),\"stereo\":\(stereo),\"codec\":\"avc1.640033\"}"
        config = json
        for c in clients.values {
            c.needsKey = true
            sendText(json, to: c)
        }
    }

    /// Packet: flags (1 = keyframe, 2 = has pose), send time in ms, then the
    /// head pose the frame was rendered from (position xyz, rotation xyzw).
    static let headerSize = 37

    func broadcast(frame: Data, isKey: Bool, pose: [Float]? = nil) {
        guard !clients.isEmpty else { return }
        var packet = Data(capacity: frame.count + Server.headerSize)
        packet.append((isKey ? 1 : 0) | (pose?.count == 7 ? 2 : 0))
        var ms = Date().timeIntervalSince1970 * 1000
        withUnsafeBytes(of: &ms) { packet.append(contentsOf: $0) }
        let floats = pose?.count == 7 ? pose! : [Float](repeating: 0, count: 7)
        floats.withUnsafeBytes { packet.append(contentsOf: $0) }
        packet.append(frame)

        var wantKey = false
        for c in clients.values {
            if c.needsKey && !isKey { wantKey = true; continue }
            // A viewer that falls behind skips ahead to the next keyframe
            // instead of building up delay.
            if c.pending > 6 { c.needsKey = true; wantKey = true; continue }
            c.needsKey = false
            c.pending += 1
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            let ctx = NWConnection.ContentContext(identifier: "frame", metadata: [meta])
            c.conn.send(content: packet, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in
                c.pending -= 1
            })
        }
        if wantKey { onKeyframeNeeded?() }
    }

    private func sendText(_ text: String, to c: Client) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        c.conn.send(content: Data(text.utf8), contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    // MARK: WebSocket in

    private func accept(_ conn: NWConnection) {
        let client = Client(conn)
        let id = ObjectIdentifier(client)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.clients[id] = client
                self.onViewersChanged?(self.clients.count)
                if let config = self.config { self.sendText(config, to: client) }
                self.onKeyframeNeeded?()
                self.receive(client)
            case .failed, .cancelled:
                if self.clients.removeValue(forKey: id) != nil {
                    self.onViewersChanged?(self.clients.count)
                }
            default:
                break
            }
        }
        conn.start(queue: .main)
    }

    private func receive(_ client: Client) {
        client.conn.receiveMessage { [weak self] data, ctx, _, error in
            guard let self else { return }
            if error != nil { client.conn.cancel(); return }
            let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close { client.conn.cancel(); return }
            if meta?.opcode == .text, let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if obj["t"] as? String == "key" {
                    client.needsKey = true
                    self.onKeyframeNeeded?()
                } else {
                    self.onMessage?(obj)
                }
            }
            self.receive(client)
        }
    }

    // MARK: HTTP

    private static let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css"]

    private func serveHTTP(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8),
                  let line = request.split(separator: "\r\n").first else { conn.cancel(); return }
            let parts = line.split(separator: " ")
            var path = parts.count > 1 ? String(parts[1]) : "/"
            if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
            if path == "/" { path = "/index.html" }
            let name = String(path.dropFirst())

            var status = "404 Not Found"
            var body = Data("Not found".utf8)
            var type = "text/plain"
            if !name.contains("/"), !name.contains(".."),
               let url = Bundle.module.url(forResource: "web", withExtension: nil)?.appendingPathComponent(name),
               let file = try? Data(contentsOf: url) {
                status = "200 OK"
                body = file
                type = Server.types[url.pathExtension] ?? "application/octet-stream"
            }
            let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}
