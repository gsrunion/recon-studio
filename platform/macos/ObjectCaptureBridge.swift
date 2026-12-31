import Foundation
import RealityKit

@main
struct ObjectCaptureBridge {
    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Object Capture failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func run() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 4 else {
            throw BridgeError.invalidArguments
        }

        guard PhotogrammetrySession.isSupported else {
            FileHandle.standardError.write(
                Data("PhotogrammetrySession is not supported on this hardware\n".utf8)
            )
            exit(2)
        }

        let input = URL(fileURLWithPath: arguments[0])
        let output = URL(fileURLWithPath: arguments[1])
        let details = arguments[2].isEmpty ? [] : arguments[2].split(separator: ",")
        let includeBounds = arguments[3] == "true"
        let session = try PhotogrammetrySession(input: input)
        var requests: [PhotogrammetrySession.Request] = try details.map { rawDetail in
            let detail = try detailLevel(String(rawDetail))
            let url = output.appendingPathComponent("model-\(rawDetail).usdz")
            return .modelFile(url: url, detail: detail)
        }
        if includeBounds {
            requests.append(.bounds)
        }

        guard !requests.isEmpty else {
            print("No requests enabled.")
            return
        }
        try session.process(requests: requests)

        var failed = false
        outputLoop: for try await event in session.outputs {
            switch event {
            case .inputComplete:
                print("Input ingested.")
            case .processingComplete:
                print("Processing complete.")
                break outputLoop
            case .processingCancelled:
                throw BridgeError.cancelled
            case .requestProgress(let request, let fraction):
                print("\(request): \(Int(fraction * 100))%")
            case .requestProgressInfo(_, let info):
                if let stage = info.processingStage {
                    print("Stage: \(stage)")
                }
            case .requestComplete(let request, let result):
                try writeResult(result, request: request, output: output)
            case .requestError(let request, let error):
                failed = true
                FileHandle.standardError.write(
                    Data("Request \(request) failed: \(error.localizedDescription)\n".utf8)
                )
            case .invalidSample(let id, let reason):
                print("Warning: invalid sample \(id): \(reason)")
            case .skippedSample(let id):
                print("Warning: skipped sample \(id)")
            case .automaticDownsampling:
                print("Warning: input was automatically downsampled.")
            case .stitchingIncomplete:
                print("Warning: stitching was incomplete.")
            @unknown default:
                print("Unrecognized Object Capture event: \(event)")
            }
        }
        if failed {
            throw BridgeError.requestFailed
        }
    }

    private static func detailLevel(
        _ value: String
    ) throws -> PhotogrammetrySession.Request.Detail {
        switch value {
        case "preview": return .preview
        case "reduced": return .reduced
        case "medium": return .medium
        case "full": return .full
        case "raw": return .raw
        case "custom": return .custom
        default: throw BridgeError.invalidDetail(value)
        }
    }

    private static func writeResult(
        _ result: PhotogrammetrySession.Result,
        request: PhotogrammetrySession.Request,
        output: URL
    ) throws {
        switch result {
        case .modelFile(let url):
            print("Artifact: \(url.path)")
        case .bounds(let bounds):
            let json: [String: [Double]] = [
                "center": [Double(bounds.center.x), Double(bounds.center.y), Double(bounds.center.z)],
                "extents": [Double(bounds.extents.x), Double(bounds.extents.y), Double(bounds.extents.z)]
            ]
            let destination = output.appendingPathComponent("bounds.json")
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: destination, options: .atomic)
            print("Artifact: \(destination.path)")
        default:
            print("Completed request: \(request)")
        }
    }
}

enum BridgeError: Error, CustomStringConvertible {
    case invalidArguments
    case invalidDetail(String)
    case cancelled
    case requestFailed

    var description: String {
        switch self {
        case .invalidArguments: return "invalid bridge arguments"
        case .invalidDetail(let value): return "unsupported detail level '\(value)'"
        case .cancelled: return "processing was cancelled"
        case .requestFailed: return "one or more requests failed"
        }
    }
}
