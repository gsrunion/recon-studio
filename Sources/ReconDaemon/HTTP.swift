import Foundation

// MARK: - Request / Response

public struct HTTPRequest {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]   // lowercased keys
    public var body: Data

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public func queryParam(_ name: String) -> String? { query[name] }
}

public struct HTTPResponse {
    public var status: Int
    public var contentType: String
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, contentType: String = "application/json",
                headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.contentType = contentType
        self.headers = headers
        self.body = body
    }

    public static func json(_ status: Int, _ object: Any) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]))
            ?? Data(#"{"error":"json encoding failed"}"#.utf8)
        return HTTPResponse(status: status, body: data)
    }

    public static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8))
    }

    public static func error(_ status: Int, _ message: String) -> HTTPResponse {
        json(status, ["error": message])
    }

    var serialized: Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

// MARK: - Parser

enum HTTPParseResult {
    case needMore
    case request(HTTPRequest)
    case bad(String)
}

enum HTTPParser {
    static let maxBody = 4 * 1024 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)

    static func parse(_ data: Data) -> HTTPParseResult {
        guard let range = data.range(of: headerEnd) else {
            return data.count > 64 * 1024 ? .bad("header too large") : .needMore
        }
        guard let head = String(data: data[data.startIndex..<range.lowerBound], encoding: .utf8) else {
            return .bad("bad headers")
        }
        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .bad("empty request") }
        lines.removeFirst()
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return .bad("bad request line") }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines {
            guard let i = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<i]).lowercased()
            let value = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard contentLength <= maxBody else { return .bad("body too large") }
        guard data.count >= range.upperBound + contentLength else { return .needMore }
        let body = data[range.upperBound..<range.upperBound + contentLength]

        var path = target
        var query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let key = kv[0].removingPercentEncoding ?? kv[0]
                query[key] = (kv.count > 1 ? kv[1].removingPercentEncoding : nil) ?? ""
            }
        }
        return .request(HTTPRequest(method: method, path: path, query: query, headers: headers, body: Data(body)))
    }
}

// MARK: - Server (small BSD-socket HTTP/1.1 server, one request per connection, IPv4)

public enum HTTPServerError: Error, CustomStringConvertible {
    case os(Int32)
    case badHost(String)

    public var description: String {
        switch self {
        case .os(let e): return String(cString: strerror(e))
        case .badHost(let h): return "invalid bind address: \(h)"
        }
    }
}

public final class HTTPServer {
    public let port: UInt16
    public var handler: (HTTPRequest) -> HTTPResponse

    private let listenFD: Int32
    private let queue = DispatchQueue(label: "recon.http", attributes: .concurrent)
    private let stateLock = NSLock()
    private var stopped = false

    public init(host: String, port: UInt16, handler: @escaping (HTTPRequest) -> HTTPResponse) throws {
        self.handler = handler
        self.port = port
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HTTPServerError.os(errno) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if host == "127.0.0.1" || host == "localhost" {
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))   // loopback only
        } else if host == "0.0.0.0" {
            addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY))
        } else {
            addr.sin_addr = in_addr(s_addr: inet_addr(host))
            if addr.sin_addr.s_addr == INADDR_NONE {
                close(fd)
                throw HTTPServerError.badHost(host)
            }
        }
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 128) == 0 else {
            let e = errno
            close(fd)
            throw HTTPServerError.os(e)
        }
        listenFD = fd
    }

    public func start() {
        queue.async { [weak self] in self?.acceptLoop() }
    }

    /// Run the accept loop on the current thread. Useful for command-line daemons
    /// that do not have a run loop driving dispatchMain().
    public func run() {
        acceptLoop()
    }

    public func stop() {
        stateLock.lock(); stopped = true; stateLock.unlock()
        close(listenFD)
    }

    private var isStopped: Bool { stateLock.withLock { stopped } }

    private func acceptLoop() {
        while !isStopped {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if isStopped { return }
                if errno == EINTR { continue }
                FileHandle.standardError.write(Data("accept failed: errno \(errno)\n".utf8))
                continue
            }
            queue.async { [weak self] in self?.serve(fd) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = Data()
        while buf.count <= 64 * 1024 + HTTPParser.maxBody {
            var chunk = [UInt8](repeating: 0, count: 32 * 1024)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buf.append(contentsOf: chunk[0..<n])
            switch HTTPParser.parse(buf) {
            case .needMore: continue
            case .bad(let why): respond(fd, .error(400, why)); return
            case .request(let req): respond(fd, handler(req)); return
            }
        }
        respond(fd, .error(413, "request too large"))
    }

    private func respond(_ fd: Int32, _ resp: HTTPResponse) {
        let data = resp.serialized
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = write(fd, base + off, raw.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }
}
