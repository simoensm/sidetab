import Foundation
import Network

enum ServerError: LocalizedError {
    case badPort

    var errorDescription: String? { "That port number can't be used." }
}

/// Serves the viewer page over HTTP on `port` and pushes video to viewers over
/// a WebSocket on `port + 1`. Both listen on this Mac's loopback interface only;
/// the tablet reaches them through the USB cable (adb reverse), never over Wi-Fi.
///
/// Text messages to the viewer: "on" / "off" (whether SideTab is switched on).
/// Binary messages: one encoded frame each (see H264Encoder).
///
/// The SideTab Android app connects to `port + 2` with plain TCP instead:
///   Mac to tablet: [4-byte big-endian length][1-byte kind][payload],
///                  kind 1 = encoded frame, kind 2 = text
///   tablet to Mac: one UTF-8 line per message, as the browser viewer sends them
final class StreamServer {
    /// All callbacks arrive on the server's own queue.
    var onViewerCountChanged: ((Int) -> Void)?
    var onKeyframeNeeded: (() -> Void)?
    var onTextMessage: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private final class Viewer {
        let connection: NWConnection
        let isNative: Bool
        var waitingForKeyframe = true
        var pendingSends = 0
        var lineBuffer = Data()

        init(connection: NWConnection, isNative: Bool) {
            self.connection = connection
            self.isNative = isNative
        }
    }

    /// True while a browser viewer is connected. Read from other queues; a stale
    /// value for a moment is harmless.
    private(set) var hasBrowserViewers = false
    /// True while the SideTab Android app is connected.
    private(set) var hasNativeViewers = false

    /// A viewer with this many frames still queued is falling behind.
    private static let backlogLimit = 30

    private let queue = DispatchQueue(label: "sidetab.server", qos: .userInteractive)
    private var listeners: [NWListener] = []
    private var viewers: [ObjectIdentifier: Viewer] = [:]
    private var webDirectory = URL(fileURLWithPath: ".")
    private var status = "off"
    private var settings: [String: String] = [:]

    /// Fingerprint of the viewer page this copy of SideTab serves. Open pages
    /// with a different one reload themselves, so the tablet never runs stale code.
    private var pageVersion = "0"

    func start(port: UInt16, webDirectory: URL) throws {
        self.webDirectory = webDirectory
        if let page = try? Data(contentsOf: webDirectory.appendingPathComponent("index.html")) {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325         // FNV-1a
            for byte in page {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
            pageVersion = String(hash, radix: 36)
        }
        settings["page"] = pageVersion
        guard let httpPort = NWEndpoint.Port(rawValue: port),
              let webSocketPort = NWEndpoint.Port(rawValue: port + 1)
        else { throw ServerError.badPort }

        let httpParameters = NWParameters.tcp
        httpParameters.requiredInterfaceType = .loopback
        httpParameters.allowLocalEndpointReuse = true
        let http = try NWListener(using: httpParameters, on: httpPort)
        http.newConnectionHandler = { [weak self] connection in
            self?.serveHTTP(connection)
        }
        watch(http, port: port)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let webSocketParameters = NWParameters(tls: nil, tcp: tcp)
        webSocketParameters.requiredInterfaceType = .loopback
        webSocketParameters.allowLocalEndpointReuse = true
        let webSocketOptions = NWProtocolWebSocket.Options()
        webSocketOptions.autoReplyPing = true
        webSocketParameters.defaultProtocolStack.applicationProtocols.insert(webSocketOptions, at: 0)
        let webSocket = try NWListener(using: webSocketParameters, on: webSocketPort)
        webSocket.newConnectionHandler = { [weak self] connection in
            self?.acceptViewer(connection, isNative: false)
        }
        watch(webSocket, port: port + 1)

        // Plain TCP for the Android app.
        guard let nativePort = NWEndpoint.Port(rawValue: port + 2) else { throw ServerError.badPort }
        let nativeTCP = NWProtocolTCP.Options()
        nativeTCP.noDelay = true
        let nativeParameters = NWParameters(tls: nil, tcp: nativeTCP)
        nativeParameters.requiredInterfaceType = .loopback
        nativeParameters.allowLocalEndpointReuse = true
        let native = try NWListener(using: nativeParameters, on: nativePort)
        native.newConnectionHandler = { [weak self] connection in
            self?.acceptViewer(connection, isNative: true)
        }
        watch(native, port: port + 2)

        listeners = [http, webSocket, native]
        http.start(queue: queue)
        webSocket.start(queue: queue)
        native.start(queue: queue)
    }

    private func watch(_ listener: NWListener, port: UInt16) {
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Log.info("Can't listen on port \(port): \(error)")
                self?.onFailure?("Port \(port) is in use. Quit any other copy of SideTab.")
            }
        }
    }

    /// Tells every viewer whether SideTab is switched on.
    func setStatus(_ newStatus: String) {
        queue.async { [weak self] in
            guard let self, self.status != newStatus else { return }
            self.status = newStatus
            for viewer in self.viewers.values {
                self.send(text: newStatus, to: viewer)
            }
        }
    }

    /// A setting for the viewer, sent as "key=value" now and to every viewer that joins later.
    func setSetting(_ key: String, _ value: String) {
        queue.async { [weak self] in
            guard let self, self.settings[key] != value else { return }
            self.settings[key] = value
            for viewer in self.viewers.values {
                self.send(text: "\(key)=\(value)", to: viewer)
            }
        }
    }

    // MARK: Viewer page

    private func serveHTTP(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            // Request line looks like: GET /path?query HTTP/1.1
            let words = request.split(separator: " ", maxSplits: 2)
            let target = words.count > 1 ? String(words[1]) : "/"
            let path = target.split(separator: "?", maxSplits: 1).first.map { String($0) } ?? "/"

            var status = "200 OK"
            var contentType = "text/html; charset=utf-8"
            var body = Data()
            if path == "/" || path == "/index.html" {
                if let page = try? Data(contentsOf: self.webDirectory.appendingPathComponent("index.html")),
                   let html = String(data: page, encoding: .utf8) {
                    body = Data(html.replacingOccurrences(of: "__PAGE_VERSION__", with: self.pageVersion).utf8)
                } else {
                    status = "500 Internal Server Error"
                    contentType = "text/plain; charset=utf-8"
                    body = Data("SideTab can't find its viewer page.".utf8)
                }
            } else {
                status = "404 Not Found"
                contentType = "text/plain; charset=utf-8"
                body = Data("Not found".utf8)
            }

            let head = "HTTP/1.1 \(status)\r\n"
                + "Content-Type: \(contentType)\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Cache-Control: no-store\r\n"
                + "Connection: close\r\n\r\n"
            var response = Data(head.utf8)
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    // MARK: Video

    private func updateViewerKinds() {
        hasBrowserViewers = viewers.values.contains { !$0.isNative }
        hasNativeViewers = viewers.values.contains { $0.isNative }
    }

    private func acceptViewer(_ connection: NWConnection, isNative: Bool) {
        let viewer = Viewer(connection: connection, isNative: isNative)
        let id = ObjectIdentifier(viewer)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.viewers[id] = viewer
                self.updateViewerKinds()
                Log.info("\(isNative ? "SideTab app" : "Browser viewer") connected (\(self.viewers.count) watching)")
                self.send(text: self.status, to: viewer)
                for (key, value) in self.settings {
                    self.send(text: "\(key)=\(value)", to: viewer)
                }
                self.onViewerCountChanged?(self.viewers.count)
                self.onKeyframeNeeded?()
                self.receive(from: viewer)
            case .failed:
                connection.cancel()
            case .cancelled:
                connection.stateUpdateHandler = nil
                if self.viewers.removeValue(forKey: id) != nil {
                    self.updateViewerKinds()
                    Log.info("Viewer disconnected (\(self.viewers.count) watching)")
                    self.onViewerCountChanged?(self.viewers.count)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// "key" asks for a fresh keyframe; everything else goes to the app.
    private func handle(text: String) {
        if text == "key" {
            onKeyframeNeeded?()
        } else {
            onTextMessage?(text)
        }
    }

    private func receive(from viewer: Viewer) {
        if viewer.isNative {
            receiveLines(from: viewer)
            return
        }
        viewer.connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil,
                  let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
            else {
                // An error, or the end of the stream: the viewer is gone.
                viewer.connection.cancel()
                return
            }
            switch metadata.opcode {
            case .close:
                viewer.connection.cancel()
                return
            case .text:
                if let data, let text = String(data: data, encoding: .utf8) {
                    self.handle(text: text)
                }
            default:
                break
            }
            self.receive(from: viewer)
        }
    }

    /// The Android app sends one message per line.
    private func receiveLines(from viewer: Viewer) {
        viewer.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                viewer.lineBuffer.append(data)
                while let newline = viewer.lineBuffer.firstIndex(of: 0x0A) {
                    let line = viewer.lineBuffer[viewer.lineBuffer.startIndex..<newline]
                    viewer.lineBuffer.removeSubrange(viewer.lineBuffer.startIndex...newline)
                    if let text = String(data: line, encoding: .utf8), !text.isEmpty {
                        self.handle(text: text)
                    }
                }
                if viewer.lineBuffer.count > 1 << 20 { viewer.lineBuffer.removeAll() }
            }
            if error != nil || isComplete {
                viewer.connection.cancel()
                return
            }
            self.receiveLines(from: viewer)
        }
    }

    /// [length][kind][payload] for the Android app.
    private static func framed(_ payload: Data, kind: UInt8) -> Data {
        var length = UInt32(payload.count + 1).bigEndian
        var data = Data(bytes: &length, count: 4)
        data.append(kind)
        data.append(payload)
        return data
    }

    private func send(text: String, to viewer: Viewer) {
        if viewer.isNative {
            viewer.connection.send(content: StreamServer.framed(Data(text.utf8), kind: 2),
                                   completion: .contentProcessed { _ in })
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "status", metadata: [metadata])
        viewer.connection.send(content: Data(text.utf8), contentContext: context, isComplete: true,
                               completion: .contentProcessed { _ in })
    }

    /// Sends one encoded frame to every viewer that can use it.
    func broadcast(_ message: Data, isKeyframe: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            var framed: Data?
            for viewer in self.viewers.values {
                if viewer.waitingForKeyframe {
                    // Join (or rejoin) on a keyframe, and only once the backlog is gone.
                    guard isKeyframe, viewer.pendingSends <= 2 else { continue }
                    viewer.waitingForKeyframe = false
                } else if viewer.pendingSends > StreamServer.backlogLimit {
                    // Too slow to keep up: drop frames instead of letting delay pile up.
                    viewer.waitingForKeyframe = true
                    continue
                }

                viewer.pendingSends += 1
                let content: Data
                let context: NWConnection.ContentContext
                if viewer.isNative {
                    content = framed ?? StreamServer.framed(message, kind: 1)
                    framed = content
                    context = .defaultMessage
                } else {
                    content = message
                    let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                    context = NWConnection.ContentContext(identifier: "frame", metadata: [metadata])
                }
                viewer.connection.send(
                    content: content,
                    contentContext: context,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] error in
                        viewer.pendingSends -= 1
                        if error != nil {
                            viewer.connection.cancel()
                        } else if viewer.pendingSends == 0 && viewer.waitingForKeyframe {
                            self?.onKeyframeNeeded?()
                        }
                    })
            }
        }
    }
}
