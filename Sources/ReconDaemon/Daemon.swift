import Foundation
import ReconKit

public enum Daemon {
    public struct Config {
        public var host = "127.0.0.1"
        public var port: UInt16 = 8732
        public var token: String?
        public var maxConcurrent = 1
        public var defaultTimeout: TimeInterval = 240
        public init() {}
    }

    /// Start the HTTP API. Returns the running server (call stop() to shut down).
    public static func start(_ config: Config) throws -> HTTPServer {
        let server = try makeServer(config)
        server.start()
        return server
    }

    static func makeServer(_ config: Config) throws -> HTTPServer {
        let manager = JobManager(maxConcurrent: config.maxConcurrent, defaultTimeout: config.defaultTimeout)
        let api = API(manager: manager, token: config.token)
        return try HTTPServer(host: config.host, port: config.port, handler: api.handle)
    }
}

/// `recon serve` entry point. Blocks in the server's accept loop.
public func serveMain(_ args: [String]) -> Never {
    let serveUsage = """
    recon serve — run as a daemon exposing an HTTP API for all reconstruction operations

    USAGE
      recon serve [--host 127.0.0.1] [--port 8732] [--token secret]
                  [--max-concurrent 1] [--timeout 240]

    OPTIONS
      --host <addr>           bind address (default 127.0.0.1; loopback-only)
      --port <n>              TCP port (default 8732)
      --token <secret>        require 'Authorization: Bearer <secret>' (except /health)
      --max-concurrent <n>    parallel reconstructions (default 1 — they are heavy)
      --timeout <s>           default stall watchdog per job (default 240; per-job override in POST)

    ENDPOINTS (JSON)
      GET    /health              liveness
      GET    /status              hardware support/limits + job counts + uptime
      GET    /options/schema      enum values + default options JSON
      POST   /jobs                {"input": path, "output": dir?, "options": {ReconOptions}, "timeout": s?}
      GET    /jobs                list all jobs
      GET    /jobs/<id>           one job (progress, stage, artifacts)
      GET    /jobs/<id>?since=N   job + events from seq N (poll for a live log)
      POST   /jobs/<id>/cancel    cancel queued/running job
      DELETE /jobs/<id>           forget a finished job (outputs kept on disk)
      GET    /jobs/<id>/files     list output files
      GET    /jobs/<id>/files/<name>   download one output file

    The "options" object accepts exactly the same JSON as the CLI's --config file.
    """
    var rest = args
    if rest.contains("--help") || rest.contains("-h") { print(serveUsage); exit(0) }
    func take(_ flag: String) -> String? {
        guard let i = rest.firstIndex(of: flag), i + 1 < rest.count else { return nil }
        let v = rest[i + 1]
        rest.removeSubrange(i...i + 1)
        return v
    }

    var config = Daemon.Config()
    if let v = take("--host") { config.host = v }
    if let v = take("--port"), let p = UInt16(v) { config.port = p }
    if let v = take("--token") { config.token = v }
    if let v = take("--max-concurrent"), let n = Int(v), n > 0 { config.maxConcurrent = n }
    if let v = take("--timeout"), let t = Double(v), t > 0 { config.defaultTimeout = t }
    if !rest.isEmpty { fputs("unknown args: \(rest)\n", stderr); exit(1) }

    let server: HTTPServer
    do { server = try Daemon.makeServer(config) } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
    print("recon daemon listening on http://\(config.host):\(server.port)")
    print("hardware: supported=\(ReconRunner.isSupported) — \(ReconRunner.limitsDescription())")
    print(config.token == nil
        ? "auth: none (pass --token to require a bearer token)"
        : "auth: bearer token required (except /health)")
    print("endpoints: recon serve --help")
    server.run()
    exit(0)
}
