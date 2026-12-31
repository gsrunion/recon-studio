import Foundation
import ReconKit

/// HTTP router over JobManager. All bodies and responses are JSON unless noted.
public final class API {
    public let manager: JobManager
    public let token: String?
    public let version: String
    private let started = Date()

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(manager: JobManager, token: String? = nil, version: String = "1.0") {
        self.manager = manager
        self.token = token
        self.version = version
    }

    public func handle(_ req: HTTPRequest) -> HTTPResponse {
        if req.method == "OPTIONS" {
            return HTTPResponse(status: 204, headers: [
                "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
                "Access-Control-Allow-Headers": "Authorization, Content-Type",
            ])
        }
        if req.path != "/health", let token {
            let provided = req.header("authorization") ?? ""
            guard provided.lowercased() == "bearer \(token.lowercased())" else {
                return .error(401, "missing or invalid bearer token")
            }
        }

        let c = req.path.split(separator: "/").map(String.init)
        switch req.method {
        case "GET":
            switch c.count {
            case 1:
                switch c[0] {
                case "health": return .json(200, ["ok": true])
                case "status": return status()
                case "jobs":
                    let jobs = manager.allSnapshots().map { jobDict($0) }
                    return .json(200, ["count": jobs.count, "jobs": jobs])
                default: break
                }
            case 2:
                if c[0] == "options", c[1] == "schema" { return schema() }
                if c[0] == "jobs" { return get(c[1], req: req) }
            case 3:
                if c[0] == "jobs" {
                    switch c[2] {
                    case "events": return get(c[1], req: req)
                    case "files":
                        guard let j = manager.snapshot(c[1]) else { return .error(404, "no such job: \(c[1])") }
                        return listFiles(j)
                    default: break
                    }
                }
            case 4:
                if c[0] == "jobs", c[2] == "files" {
                    guard let j = manager.snapshot(c[1]) else { return .error(404, "no such job: \(c[1])") }
                    return getFile(j, c[3])
                }
            default: break
            }
            return .error(404, "no such endpoint: GET \(req.path)")
        case "POST":
            if c.count == 1, c[0] == "jobs" { return create(req) }
            if c.count == 3, c[0] == "jobs", c[2] == "cancel" {
                switch manager.cancel(c[1]) {
                case .notFound: return .error(404, "no such job: \(c[1])")
                case .alreadyFinished: return .error(409, "job already \(manager.snapshot(c[1])?.status ?? "?")")
                case .requested: return .json(200, ["ok": true, "id": c[1]])
                }
            }
            return .error(404, "no such endpoint: POST \(req.path)")
        case "DELETE":
            if c.count == 2, c[0] == "jobs" {
                guard manager.delete(c[1]) else {
                    guard let j = manager.snapshot(c[1]) else { return .error(404, "no such job: \(c[1])") }
                    return .error(409, "job still \(j.status) — cancel first")
                }
                return .json(200, ["ok": true, "id": c[1]])
            }
            return .error(404, "no such endpoint: DELETE \(req.path)")
        default:
            return .error(404, "no such endpoint: \(req.method) \(req.path)")
        }
    }

    // MARK: - Endpoints

    private func status() -> HTTPResponse {
        .json(200, [
            "ok": true,
            "version": version,
            "uptimeSeconds": Int(Date().timeIntervalSince(started)),
            "hardware": [
                "supported": JobManager.isSupported,
                "limits": JobManager.limitsDescription,
            ],
            "jobs": manager.counts(),
        ])
    }

    private func schema() -> HTTPResponse {
        var d: [String: Any] = [
            "detailLevels": DetailLevel.allCases.map { $0.rawValue },
            "featureSensitivity": FeatureSensitivity.allCases.map { $0.rawValue },
            "sampleOrdering": SampleOrdering.allCases.map { $0.rawValue },
            "meshPrimitive": MeshPrimitive.allCases.map { $0.rawValue },
            "textureDimensions": TextureDimension.allCases.map { $0.rawValue },
            "checkpointMode": "\"auto\" | \"none\" | \"<dir>\"",
            "textureFormat": "\"png\" | \"jpeg[:0.0-1.0]\"",
        ]
        if let data = try? JSONEncoder().encode(ReconOptions()),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            d["defaultOptions"] = obj
        }
        return .json(200, d)
    }

    private struct JobBody: Decodable {
        let input: String
        let output: String?
        let options: ReconOptions?
        let timeout: Double?
    }

    private func create(_ req: HTTPRequest) -> HTTPResponse {
        guard JobManager.isSupported else {
            return .error(503, "PhotogrammetrySession.isSupported == false on this machine (needs Apple Silicon or ray-tracing GPU)")
        }
        guard let body = try? JSONDecoder().decode(JobBody.self, from: req.body) else {
            return .error(400, "invalid JSON body — expected {\"input\": path, \"output\": dir?, \"options\": {...}, \"timeout\": s?}")
        }
        let input = URL(fileURLWithPath: (body.input as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: input.path) else {
            return .error(400, "input not found: \(input.path)")
        }
        let output = body.output.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let job = manager.submit(input: input, output: output,
                                 options: body.options ?? ReconOptions(), timeout: body.timeout)
        return .json(202, jobDict(job))
    }

    private func get(_ id: String, req: HTTPRequest) -> HTTPResponse {
        guard let j = manager.snapshot(id) else { return .error(404, "no such job: \(id)") }
        if let sinceStr = req.queryParam("since"), let since = Int(sinceStr) {
            let evs = manager.eventsSince(id, since).map(eventDict)
            let next = evs.last.flatMap { ($0["seq"] as? Int).map { $0 + 1 } } ?? since
            return .json(200, ["job": jobDict(j), "events": evs, "next": next])
        }
        return .json(200, jobDict(j))
    }

    private func listFiles(_ j: JobManager.Job) -> HTTPResponse {
        let dir = URL(fileURLWithPath: j.output)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) else {
            return .json(200, ["output": j.output, "files": []])
        }
        let files: [[String: Any]] = items.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            var d: [String: Any] = ["name": url.lastPathComponent,
                                    "download": "/jobs/\(j.id)/files/\(url.lastPathComponent)"]
            if values?.isDirectory == true { d["bytes"] = NSNull() }
            else { d["bytes"] = values?.fileSize ?? 0 }
            return d
        }
        return .json(200, ["output": j.output, "files": files])
    }

    private func getFile(_ j: JobManager.Job, _ name: String) -> HTTPResponse {
        guard !name.contains("/"), !name.contains("..") else { return .error(400, "bad file name") }
        let dir = URL(fileURLWithPath: j.output).standardizedFileURL
        let url = dir.appendingPathComponent(name).standardizedFileURL
        guard url.path.hasPrefix(dir.path + "/"),
              let data = FileManager.default.contents(atPath: url.path) else {
            return .error(404, "no such file: \(name)")
        }
        return HTTPResponse(status: 200, contentType: Self.contentType(name),
                            headers: ["Content-Disposition": "attachment; filename=\"\(name)\""],
                            body: data)
    }

    static func contentType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "usdz": return "model/vnd.usdz+zip"
        case "json": return "application/json"
        case "zip": return "application/zip"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "obj", "mtl", "ply": return "text/plain"
        default: return "application/octet-stream"
        }
    }

    // MARK: - JSON shapes

    func jobDict(_ j: JobManager.Job, events: [[String: Any]]? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "id": j.id,
            "input": j.input,
            "output": j.output,
            "status": j.status,
            "timeout": j.timeout,
            "createdAt": Self.iso.string(from: j.createdAt),
        ]
        if let s = j.startedAt { d["startedAt"] = Self.iso.string(from: s) }
        if let f = j.finishedAt { d["finishedAt"] = Self.iso.string(from: f) }
        if let e = j.error { d["error"] = e }
        if !j.progress.isEmpty { d["progress"] = j.progress }
        if let st = j.stage { d["stage"] = st }
        if let eta = j.eta { d["estimatedRemaining"] = eta }
        d["artifacts"] = j.artifacts.map { ["label": $0.label, "path": $0.path, "bytes": $0.bytes] }
        if let ev = events { d["events"] = ev }
        return d
    }

    func eventDict(_ e: (seq: Int, t: Date, type: String, message: String)) -> [String: Any] {
        ["seq": e.seq, "t": Self.iso.string(from: e.t), "type": e.type, "message": e.message]
    }
}
