import Foundation
import Network

/// Serves the bundled game folder over `http://127.0.0.1:<port>`.
///
/// Why a tiny HTTP server instead of `file://` or a custom `WKURLSchemeHandler`:
/// RPG Maker MZ ships an Emscripten build of Effekseer (`js/libs/effekseer.min.js`)
/// that calls `WebAssembly.instantiateStreaming()`, which fails unless the
/// response MIME type is exactly `application/wasm`. It also does plain `fetch()`
/// for locale/plugin data and relies on `localforage` (IndexedDB) for saves.
/// A real HTTP origin with an explicit MIME table makes all of that behave the
/// same way it does in the desktop Chromium build.
final class LocalFileServer {

    private let root: URL
    private let queue = DispatchQueue(label: "game.localserver", attributes: .concurrent)
    private var listener: NWListener?
    private let preferredPort: UInt16
    private(set) var port: UInt16 = 0

    init(root: URL, preferredPort: UInt16 = 0) {
        self.root = root.standardizedFileURL
        self.preferredPort = preferredPort
    }

    /// `true` when the game is served from the port configured for this app.
    ///
    /// This matters more than it looks: WebKit keys IndexedDB / localStorage by
    /// `scheme://host:port`, so RPG Maker's `localforage` saves live under the
    /// origin of the current run. An ephemeral port would therefore hand the
    /// player a fresh, empty save store on every launch.
    var isOnPreferredPort: Bool { preferredPort != 0 && port == preferredPort }

    /// Starts listening on loopback, preferring the app's stable port so the
    /// save database keeps its origin across launches. A short retry loop
    /// covers the socket of a previous instance that is still being released;
    /// the fixed range and finally an ephemeral port are only fallbacks.
    @discardableResult
    func start() -> Bool {
        if preferredPort != 0 {
            if startOnFixedPort(preferredPort, attempts: 5) {
                NSLog("[game] serving on stable port %d", Int(preferredPort))
                return true
            }
            NSLog("[game] stable port %d busy - falling back (saves stay in the old origin)",
                  Int(preferredPort))
        }

        for candidate in Self.fallbackPorts where candidate != preferredPort {
            if startOnFixedPort(candidate) { return true }
        }
        return startLoopbackEphemeral()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private static let fallbackPorts: [UInt16] = [8765, 8766, 8767, 8768, 8769]

    private func startLoopbackEphemeral() -> Bool {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        guard let listener = try? NWListener(using: parameters) else { return false }
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = listener.port?.rawValue ?? 0
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)

        _ = ready.wait(timeout: .now() + 5)

        if port != 0 {
            return true
        }
        listener.cancel()
        self.listener = nil
        return false
    }

    private func startOnFixedPort(_ candidate: UInt16, attempts: Int = 1) -> Bool {
        for attempt in 0..<max(1, attempts) {
            if attempt > 0 {
                // The old listener of a relaunched app can take a moment to let
                // go of the socket; a few short retries are enough.
                Thread.sleep(forTimeInterval: 0.25)
            }
            if bindFixed(candidate) { return true }
        }
        return false
    }

    private func bindFixed(_ candidate: UInt16) -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: candidate) else { return false }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: parameters, on: nwPort) else { return false }
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        var bound = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                bound = true
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)

        _ = ready.wait(timeout: .now() + 5)

        if bound {
            self.port = candidate
            return true
        }
        listener.cancel()
        self.listener = nil
        return false
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.readRequest(on: connection, buffer: Data())
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data = data {
                accumulated.append(data)
            }

            if let marker = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let head = accumulated.subdata(in: 0..<marker.lowerBound)
                self.respond(on: connection, requestHead: String(decoding: head, as: UTF8.self))
                return
            }

            if error != nil || isComplete || accumulated.count > 64 * 1024 {
                connection.cancel()
                return
            }
            self.readRequest(on: connection, buffer: accumulated)
        }
    }

    private func respond(on connection: NWConnection, requestHead: String) {
        guard let requestLine = requestHead.components(separatedBy: "\r\n").first else {
            connection.cancel()
            return
        }

        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }

        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            send(on: connection, status: "405 Method Not Allowed",
                 mime: "text/plain; charset=utf-8", body: Data("Method not allowed".utf8), headOnly: true)
            return
        }

        var path = parts[1]
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        if let fragment = path.firstIndex(of: "#") { path = String(path[..<fragment]) }
        path = path.removingPercentEncoding ?? path
        if path.isEmpty || path == "/" { path = "/index.html" }

        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let target = root.appendingPathComponent(relative).standardizedFileURL

        // Never serve anything outside the bundled game folder.
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
            send(on: connection, status: "403 Forbidden",
                 mime: "text/plain; charset=utf-8", body: Data("Forbidden".utf8), headOnly: method == "HEAD")
            return
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            let body = Data("Not found: \(relative)".utf8)
            send(on: connection, status: "404 Not Found",
                 mime: "text/plain; charset=utf-8", body: body, headOnly: method == "HEAD")
            return
        }

        let body = (try? Data(contentsOf: target, options: .mappedIfSafe)) ?? Data()
        send(on: connection, status: "200 OK",
             mime: LocalFileServer.mimeType(for: target.pathExtension),
             body: body, headOnly: method == "HEAD")
    }

    private func send(on connection: NWConnection, status: String, mime: String, body: Data, headOnly: Bool) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Connection: close\r\n\r\n"

        var payload = Data(head.utf8)
        if !headOnly {
            payload.append(body)
        }

        connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - MIME types

    static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        // Required by Effekseer's instantiateStreaming(); without it the game
        // never boots past the loading spinner.
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "ogg", "oga": return "audio/ogg"
        case "m4a", "mp4": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "txt": return "text/plain; charset=utf-8"
        case "webmanifest": return "application/manifest+json"
        default: return "application/octet-stream"
        }
    }
}
