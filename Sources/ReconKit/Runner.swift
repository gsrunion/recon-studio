import Foundation
import RealityKit
import simd

// MARK: - Events streamed while a reconstruction runs

public enum ReconEvent {
    case log(String)
    case warning(String)
    case progress(label: String, fraction: Double)
    case stage(String?, estimatedRemaining: TimeInterval?)
    case artifact(label: String, url: URL)
    case entity(ModelEntity)
    case finished
    case cancelled
}

public enum ReconFailure: LocalizedError {
    case requestFailed(String)
    case stalled

    public var errorDescription: String? {
        switch self {
        case .requestFailed(let l): return "request failed: \(l)"
        case .stalled: return "session stalled — cancelled by watchdog"
        }
    }
}

/// Mutable timestamp of the last *progress* signal, for the stall watchdog.
/// A hung session (e.g. modelEntity on macOS 27.3) keeps emitting identical progress
/// ticks, so event arrival alone is not proof of life — only changed progress is.
final class ActivityBox {
    var last = Date()
    private var lastFrac: [String: Double] = [:]
    private var lastStage: String? = nil

    func note(_ event: ReconEvent) {
        switch event {
        case .progress(let label, let f):
            guard abs((lastFrac[label] ?? -1) - f) >= 0.001 else { return }
            lastFrac[label] = f
            last = Date()
        case .stage(let stage, _):
            guard stage != lastStage else { return }
            lastStage = stage
            last = Date()
        case .warning, .artifact, .entity, .finished, .cancelled:
            last = Date()
        case .log:
            break
        }
    }
}

/// One-shot continuation wrapper so loop and watchdog can race to finish run().
final class ContBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
    func resume(_ v: Bool) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}

// MARK: - Runner

public final class ReconRunner {
    private var session: PhotogrammetrySession?

    public static var isSupported: Bool { PhotogrammetrySession.isSupported }

    public static func limitsDescription() -> String {
        if #available(macOS 14.0, *) {
            let l = PhotogrammetrySession.limits
            return "max images: \(l.maximumNumberOfInputImages), max input dimension: \(l.maximumInputImageDimension)"
        }
        return "limits unavailable"
    }

    public init() {}

    public func cancel() { session?.cancel() }

    public func run(input: URL, output: URL, options: ReconOptions, stallTimeout: TimeInterval = 240,
                    events: @escaping (ReconEvent) -> Void) async throws {
        let activity = ActivityBox()
        let onEvent: (ReconEvent) -> Void = { e in activity.note(e); events(e) }
        let fm = FileManager.default
        try fm.createDirectory(at: output, withIntermediateDirectories: true)

        let config = options.makeConfiguration(outputDir: output)
        onEvent(.log("Configuration: sensitivity=\(options.featureSensitivity.rawValue) ordering=\(options.sampleOrdering.rawValue) masking=\(options.objectMaskingEnabled) ignoreBBox=\(options.ignoreBoundingBox) mesh=\(options.meshPrimitive.rawValue) checkpoint=\(config.checkpointDirectory?.path ?? "none")"))
        onEvent(.log("Hardware: \(ReconRunner.limitsDescription())"))

        let session = try PhotogrammetrySession(input: input, configuration: config)
        self.session = session

        let requests = options.makeRequests(outputDir: output)
        if requests.isEmpty {
            onEvent(.warning("No requests enabled — nothing to do."))
            return
        }
        onEvent(.log("Batching \(requests.count) request(s): \(requests.map(requestLabel).joined(separator: ", "))"))

        let started = Date()
        var hadError = false
        var sawCancel = false

        let loop = Task { () throws -> Void in
            for try await out in session.outputs {
                switch out {
                case .inputComplete:
                    onEvent(.log("Input ingested."))
                case .processingComplete:
                    onEvent(.log(String(format: "Processing complete in %.1f s.", Date().timeIntervalSince(started))))
                    onEvent(.finished)
                    return
                case .processingCancelled:
                    onEvent(.warning("Processing cancelled."))
                    sawCancel = true
                    onEvent(.cancelled)
                    return
                case .requestProgress(let req, let fraction):
                    onEvent(.progress(label: requestLabel(req), fraction: fraction))
                case .requestProgressInfo(_, let info):
                    let stage = info.processingStage.map { String(describing: $0) }
                    onEvent(.stage(stage, estimatedRemaining: info.estimatedRemainingTime))
                case .requestComplete(let req, let result):
                    try handleResult(result, for: req, output: output, events: onEvent)
                case .requestError(let req, let error):
                    hadError = true
                    onEvent(.warning("Request \(requestLabel(req)) failed: \(error.localizedDescription)"))
                case .invalidSample(let id, let reason):
                    onEvent(.warning("Invalid sample #\(id): \(reason)"))
                case .skippedSample(let id):
                    onEvent(.warning("Skipped sample #\(id)"))
                case .automaticDownsampling:
                    onEvent(.warning("Automatic downsampling: inputs were silently reduced under resource pressure — expect lower quality."))
                case .stitchingIncomplete:
                    onEvent(.warning("Stitching incomplete: some images could not be stitched into the model."))
                @unknown default:
                    onEvent(.log("Output: \(out)"))
                }
            }
        }

        try session.process(requests: requests)

        // Stall watchdog: some requests (e.g. modelEntity on macOS 27.3) never complete AND
        // the deadlocked engine can ignore cancel(). Detect the stall, cancel, give a grace
        // period, then abandon the session so run() returns regardless. The outputs loop may
        // be stuck forever in this case, so we race it against the watchdog with a one-shot
        // continuation (a TaskGroup would join the stuck loop task and hang too).
        var loopError: Error?
        let stalled = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let box = ContBox(cont)
            Task {
                do { try await loop.value } catch { loopError = error }
                box.resume(false)
            }
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if Task.isCancelled { return }
                    if !session.isProcessing { box.resume(false); return }
                    if Date().timeIntervalSince(activity.last) > stallTimeout {
                        onEvent(.warning("No progress for \(Int(stallTimeout)) s — cancelling (watchdog)."))
                        session.cancel()
                        for _ in 0..<6 {   // 30 s grace for the engine to honor cancel()
                            try? await Task.sleep(nanoseconds: 5_000_000_000)
                            if Task.isCancelled { return }
                            if !session.isProcessing { box.resume(false); return }
                        }
                        onEvent(.warning("Engine ignored cancellation — abandoning the stalled session."))
                        onEvent(.cancelled)
                        box.resume(true)
                        return
                    }
                }
            }
        }
        if let loopError { throw loopError }
        if stalled || sawCancel { throw ReconFailure.stalled }
        if hadError { throw ReconFailure.requestFailed("one or more requests failed (see log)") }
    }

    private func handleResult(_ result: PhotogrammetrySession.Result, for req: PhotogrammetrySession.Request,
                              output: URL, events: (ReconEvent) -> Void) throws {
        switch result {
        case .modelFile(let url):
            events(.artifact(label: requestLabel(req), url: url))
        case .modelEntity(let entity):
            events(.log("modelEntity ready"))
            events(.entity(entity))
        case .bounds(let bbox):
            events(.log(String(format: "bounds: center=(%.3f %.3f %.3f) extents=(%.3f %.3f %.3f)",
                               bbox.center.x, bbox.center.y, bbox.center.z, bbox.extents.x, bbox.extents.y, bbox.extents.z)))
            let json: [String: Any] = [
                "center": [bbox.center.x, bbox.center.y, bbox.center.z].map { Double($0) },
                "extents": [bbox.extents.x, bbox.extents.y, bbox.extents.z].map { Double($0) },
            ]
            let url = output.appendingPathComponent("bounds.json")
            try JSONSerialization.data(withJSONObject: json, options: .prettyPrinted).write(to: url)
            events(.artifact(label: "bounds", url: url))
        case .pointCloud(let cloud):
            let url = output.appendingPathComponent("pointcloud.ply")
            try Artifacts.writePLY(cloud, to: url)
            events(.log("pointCloud: \(cloud.points.count) points"))
            events(.artifact(label: "pointCloud", url: url))
        case .poses(let poses):
            let url = output.appendingPathComponent("poses.json")
            try Artifacts.writePoses(poses, to: url)
            events(.log("poses: \(poses.posesBySample.count) camera poses"))
            events(.artifact(label: "poses", url: url))
        @unknown default:
            events(.log("(unknown request result)"))
        }
    }
}

// MARK: - Artifact writers

enum Artifacts {
    static func writePLY(_ cloud: PhotogrammetrySession.PointCloud, to url: URL) throws {
        var data = Data()
        let header = """
        ply
        format binary_little_endian 1.0
        comment generated by ReconStudio
        element vertex \(cloud.points.count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        property uchar alpha
        end_header
        """
        data.append(header.data(using: .ascii)!)
        data.append(Data([0x0A]))
        data.reserveCapacity(cloud.points.count * 16)
        for p in cloud.points {
            var xyz = [p.position.x, p.position.y, p.position.z]
            data.append(Data(bytes: &xyz, count: 12))
            let rgba: [UInt8] = [p.color.x, p.color.y, p.color.z, p.color.w]
            data.append(contentsOf: rgba)
        }
        try data.write(to: url)
    }

    static func writePoses(_ poses: PhotogrammetrySession.Poses, to url: URL) throws {
        var entries: [[String: Any]] = []
        for (sample, pose) in poses.posesBySample.sorted(by: { $0.key < $1.key }) {
            var entry: [String: Any] = ["sample": sample]
            if let u = poses.urlsBySample[sample] { entry["url"] = u.path }
            let m = pose.transform.matrix
            entry["transform_column_major"] = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
                .map { [$0.x, $0.y, $0.z, $0.w].map { Double($0) } }
            entry["translation"] = [Double(pose.translation.x), Double(pose.translation.y), Double(pose.translation.z)]
            entry["rotation_axis_angle"] = [Double(pose.rotation.axis.x), Double(pose.rotation.axis.y), Double(pose.rotation.axis.z), Double(pose.rotation.angle)]
            if #available(macOS 26.0, *), let k = pose.intrinsics {
                entry["intrinsics_row_major"] = [k.columns.0, k.columns.1, k.columns.2]
                    .map { [$0.x, $0.y, $0.z].map { Double($0) } }
            }
            entries.append(entry)
        }
        let json: [String: Any] = [
            "count": entries.count,
            "note": "Estimated camera poses in the reconstruction's coordinate system (RealityKit PhotogrammetrySession .poses).",
            "poses": entries,
        ]
        try JSONSerialization.data(withJSONObject: json, options: .prettyPrinted).write(to: url)
    }
}
