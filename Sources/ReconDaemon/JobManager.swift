import Foundation
import ReconKit

/// Job queue around ReconRunner, shared by the HTTP API. Reconstruction is heavy, so
/// jobs run one at a time by default (maxConcurrent). Thread-safe via lock; events
/// arrive on RealityKit session threads and must keep their order, hence a lock-based
/// class rather than an actor (actors would reorder the per-job event hops).
public final class JobManager {
    public struct Job {
        public let id: String
        public let input: String
        public let output: String
        public let options: ReconOptions
        public let timeout: TimeInterval
        public var status = "queued"          // queued | running | succeeded | failed | cancelled
        public var createdAt = Date()
        public var startedAt: Date?
        public var finishedAt: Date?
        public var error: String?
        public var cancelRequested = false
        public var progress: [String: Double] = [:]
        public var stage: String?
        public var eta: Double?
        public var artifacts: [(label: String, path: String, bytes: Int64)] = []
        public var events: [(seq: Int, t: Date, type: String, message: String)] = []
        public var nextSeq = 0
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var order: [String] = []
    private var runners: [String: ReconRunner] = [:]
    private var active = 0

    public let maxConcurrent: Int
    public let defaultTimeout: TimeInterval

    public static var isSupported: Bool { ReconRunner.isSupported }
    public static var limitsDescription: String { ReconRunner.limitsDescription() }

    public init(maxConcurrent: Int = 1, defaultTimeout: TimeInterval = 240) {
        self.maxConcurrent = maxConcurrent
        self.defaultTimeout = defaultTimeout
    }

    // MARK: - Submit / schedule

    @discardableResult
    public func submit(input: URL, output: URL?, options: ReconOptions, timeout: TimeInterval?) -> Job {
        let out = (output ?? input.deletingPathExtension().appendingPathExtension("recon")).standardizedFileURL
        var job = Job(id: String(UUID().uuidString.prefix(8)),
                      input: input.standardizedFileURL.path,
                      output: out.path,
                      options: options,
                      timeout: timeout ?? defaultTimeout)
        appendEventLocked(&job, "log", "queued: \(job.input)")
        lock.lock()
        jobs[job.id] = job
        order.append(job.id)
        scheduleLocked()
        let snap = jobs[job.id]!
        lock.unlock()
        return snap
    }

    private func scheduleLocked() {
        while active < maxConcurrent,
              let next = order.first(where: { jobs[$0]?.status == "queued" }) {
            active += 1
            jobs[next]?.status = "running"
            jobs[next]?.startedAt = Date()
            if var j = jobs[next] { appendEventLocked(&j, "log", "started"); jobs[next] = j }
            Task.detached { [weak self] in await self?.execute(next) }
        }
    }

    private func execute(_ id: String) async {
        guard let job = snapshot(id) else { return }
        let runner = ReconRunner()
        lock.withLock { runners[id] = runner }
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recond-\(id)")
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: workDir)
            lock.withLock { runners[id] = nil; active -= 1; scheduleLocked() }
        }

        let onEvent: (ReconEvent) -> Void = { [weak self] e in self?.note(id, e) }
        do {
            let root = try InputResolver.materialize(URL(fileURLWithPath: job.input), into: workDir) { [weak self] s in
                self?.appendEvent(id, "log", s)
            }
            let (dir, count) = try InputResolver.findImagesDir(in: root)
            appendEvent(id, "log", "Input: \(dir.path) (\(count) images)")
            appendEvent(id, "log", "Output: \(job.output)")
            try await runner.run(input: dir,
                                 output: URL(fileURLWithPath: job.output),
                                 options: job.options,
                                 stallTimeout: job.timeout,
                                 events: onEvent)
            finish(id, status: "succeeded")
        } catch {
            var stalled = false
            if case ReconFailure.stalled = error { stalled = true }
            let cancelled = lock.withLock { jobs[id]?.cancelRequested ?? false }
            if cancelled || stalled {
                finish(id, status: "cancelled", error: error.localizedDescription)
            } else {
                finish(id, status: "failed", error: error.localizedDescription)
            }
        }
    }

    // MARK: - Events

    private func note(_ id: String, _ event: ReconEvent) {
        lock.lock(); defer { lock.unlock() }
        guard var j = jobs[id] else { return }
        switch event {
        case .log(let s):
            appendEventLocked(&j, "log", s)
        case .warning(let s):
            appendEventLocked(&j, "warning", s)
        case .progress(let label, let f):
            let prev = j.progress[label] ?? -1
            j.progress[label] = f
            if abs(f - prev) >= 0.01 || f >= 1 {
                appendEventLocked(&j, "progress", String(format: "%@ %.0f%%", label, f * 100))
            }
        case .stage(let stage, let eta):
            j.stage = stage
            j.eta = eta
            if let stage {
                appendEventLocked(&j, "stage", eta.map { String(format: "%@ (ETA %.0fs)", stage, $0) } ?? stage)
            }
        case .artifact(let label, let url):
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let bytes = (attrs?[.size] as? Int64) ?? 0
            j.artifacts.append((label, url.path, bytes))
            appendEventLocked(&j, "artifact", "\(label): \(url.path)")
        case .entity:
            appendEventLocked(&j, "log", "modelEntity delivered")
        case .finished:
            appendEventLocked(&j, "log", "processing complete")
        case .cancelled:
            appendEventLocked(&j, "warning", "processing cancelled")
        }
        jobs[id] = j
    }

    private func appendEvent(_ id: String, _ type: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        guard var j = jobs[id] else { return }
        appendEventLocked(&j, type, message)
        jobs[id] = j
    }

    private func appendEventLocked(_ j: inout Job, _ type: String, _ message: String) {
        j.events.append((j.nextSeq, Date(), type, message))
        j.nextSeq += 1
    }

    private func finish(_ id: String, status: String, error: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard var j = jobs[id] else { return }
        j.status = status
        j.finishedAt = Date()
        j.error = error
        j.stage = nil
        j.eta = nil
        if status == "succeeded" {
            appendEventLocked(&j, "log", "succeeded")
        } else {
            appendEventLocked(&j, "warning", "\(status): \(error ?? "")")
        }
        jobs[id] = j
    }

    // MARK: - Control / queries

    public enum CancelOutcome { case notFound, alreadyFinished, requested }

    public func cancel(_ id: String) -> CancelOutcome {
        lock.lock(); defer { lock.unlock() }
        guard var j = jobs[id] else { return .notFound }
        switch j.status {
        case "queued":
            j.status = "cancelled"
            j.finishedAt = Date()
            appendEventLocked(&j, "warning", "cancelled while queued")
            jobs[id] = j
            return .requested
        case "running":
            j.cancelRequested = true
            jobs[id] = j
            appendEventLocked(&j, "warning", "cancellation requested")
            runners[id]?.cancel()
            return .requested
        default:
            return .alreadyFinished
        }
    }

    /// Remove a finished job record (outputs on disk are kept).
    public func delete(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let j = jobs[id], j.status != "queued", j.status != "running" else { return false }
        jobs.removeValue(forKey: id)
        order.removeAll { $0 == id }
        return true
    }

    public func snapshot(_ id: String) -> Job? { lock.withLock { jobs[id] } }

    public func allSnapshots() -> [Job] { lock.withLock { order.compactMap { jobs[$0] } } }

    public func eventsSince(_ id: String, _ since: Int) -> [(seq: Int, t: Date, type: String, message: String)] {
        lock.withLock { jobs[id].map { e in e.events.filter { $0.seq >= since } } ?? [] }
    }

    public func counts() -> [String: Int] {
        lock.withLock {
            var c: [String: Int] = [:]
            for j in jobs.values { c[j.status, default: 0] += 1 }
            return c
        }
    }
}
