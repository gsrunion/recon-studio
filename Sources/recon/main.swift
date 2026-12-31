import Foundation
import ReconKit
import ReconDaemon

// Daemon mode: `recon serve` — HTTP API for all operations (see: recon serve --help).
if CommandLine.arguments.dropFirst().first == "serve" {
    serveMain(Array(CommandLine.arguments.dropFirst(2)))
}

let usage = """
recon — Apple Object Capture (PhotogrammetrySession) front-end

USAGE
  recon --input <images.zip|images dir> [--output <dir>] [options]

INPUT / OUTPUT
  -i, --input <path>        zip or folder of images (required)
  -o, --output <dir>        output dir (default: <input-name>-recon next to input)
      --config <file.json>  load ReconOptions JSON, then apply later flags on top

CONFIGURATION (PhotogrammetrySession.Configuration)
      --feature-sensitivity normal|high
      --sample-ordering     unordered|sequential
      --masking             honor per-sample object masks (flag)
      --ignore-bbox         ignore embedded bounding boxes (flag)
      --checkpoint          auto|none|<dir>   (default auto)
      --mesh                triangle|quad
      --custom-polygons     N                 (custom detail max polygon count)
      --custom-texture-dim  1k|2k|4k|8k|16k
      --custom-maps         comma list: diffuse,normal,ao,roughness,displacement|all|none
      --texture-format      png | jpeg[:0.0-1.0]

REQUESTS
      --usdz d1,d2,...      USDZ detail levels: preview|reduced|medium|full|raw|custom
                            (default: reduced; pass empty "" to skip USDZ)
      --obj [detail]        also write OBJ + maps into a directory (default detail medium)
      --entity [detail]     in-memory modelEntity request (reported, not saved)
      --poses               request camera poses  -> poses.json
      --pointcloud          request point cloud   -> pointcloud.ply
      --bounds              request bounds        -> bounds.json (default on)
      --no-bounds           disable bounds request

GEOMETRY (Request.Geometry: crop volume + root transform)
      --crop cx,cy,cz,ex,ey,ez    capture-volume crop (center + extents, meters)
      --scale s
      --rotate x,y,z        euler degrees
      --translate x,y,z

      --timeout <s>         stall watchdog: cancel if no progress for N seconds (default 240)

DAEMON
  recon serve [--host 127.0.0.1] [--port 8732] [--token secret]
              run as a daemon exposing an HTTP API for all of the above
              (details: recon serve --help)

      --help                this message
"""

setvbuf(stdout, nil, _IONBF, 0)

var args = Array(CommandLine.arguments.dropFirst())
func nextValue(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}
/// Flag optionally followed by a value; the value is only consumed if it parses.
func optionalValue(_ flag: String, isValid: (String) -> Bool) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    if i + 1 < args.count, isValid(args[i + 1]) {
        let v = args[i + 1]
        args.removeSubrange(i...i + 1)
        return v
    }
    args.remove(at: i)
    return nil
}
/// `--flag [detail]`: present with optional detail level.
func flagWithOptionalDetail(_ flag: String) -> (present: Bool, detail: DetailLevel?) {
    guard let i = args.firstIndex(of: flag) else { return (false, nil) }
    if i + 1 < args.count, let d = DetailLevel(rawValue: args[i + 1]) {
        args.removeSubrange(i...i + 1)
        return (true, d)
    }
    args.remove(at: i)
    return (true, nil)
}
func takeFlag(_ flag: String) -> Bool {
    guard let i = args.firstIndex(of: flag) else { return false }
    args.remove(at: i)
    return true
}

if takeFlag("--help") || args.isEmpty { print(usage); exit(0) }

var options = ReconOptions()
if let cfgPath = nextValue("--config") {
    let url = URL(fileURLWithPath: (cfgPath as NSString).expandingTildeInPath)
    do { options = try JSONDecoder().decode(ReconOptions.self, from: Data(contentsOf: url)) }
    catch { fputs("bad config: \(error)\n", stderr); exit(1) }
}

guard let inputArg = nextValue("--input") ?? nextValue("-i") else {
    fputs("error: --input required\n\n\(usage)\n", stderr); exit(1)
}
let inputURL = URL(fileURLWithPath: (inputArg as NSString).expandingTildeInPath)
var outputURL: URL? = (nextValue("--output") ?? nextValue("-o")).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
if outputURL == nil {
    outputURL = inputURL.deletingPathExtension()
        .appendingPathExtension("recon")
        .absoluteURL
}
let output = outputURL!

// Configuration flags
if let v = nextValue("--feature-sensitivity"), let x = FeatureSensitivity(rawValue: v) { options.featureSensitivity = x }
if let v = nextValue("--sample-ordering"), let x = SampleOrdering(rawValue: v) { options.sampleOrdering = x }
if takeFlag("--masking") { options.objectMaskingEnabled = true }
if takeFlag("--ignore-bbox") { options.ignoreBoundingBox = true }
if let v = nextValue("--checkpoint") {
    switch v {
    case "auto": options.checkpointMode = .auto
    case "none": options.checkpointMode = .none
    default: options.checkpointMode = .custom(path: v)
    }
}
if let v = nextValue("--mesh"), let x = MeshPrimitive(rawValue: v) { options.meshPrimitive = x }
if let v = nextValue("--custom-polygons"), let n = UInt(v) { options.customDetail.maximumPolygonCount = n }
if let v = nextValue("--custom-texture-dim"),
   let x = TextureDimension.allCases.first(where: { $0.rawValue == v.lowercased() }) {
    options.customDetail.textureDimension = x
}
if let v = nextValue("--custom-maps") {
    let parts = Set(v.lowercased().split(separator: ",").map(String.init))
    if parts.contains("all") { options.customDetail.textureMaps = .all }
    else if parts.contains("none") { options.customDetail.textureMaps = .none }
    else {
        var m = TextureMapSet.none
        if parts.contains("diffuse") { m.diffuse = true }
        if parts.contains("normal") { m.normal = true }
        if parts.contains("ao") || parts.contains("ambientocclusion") { m.ambientOcclusion = true }
        if parts.contains("roughness") { m.roughness = true }
        if parts.contains("displacement") { m.displacement = true }
        options.customDetail.textureMaps = m
    }
}
if let v = nextValue("--texture-format"), let f = TextureFormat.parse(v) { options.customDetail.textureFormat = f }

// Request flags
func parseDetails(_ s: String?) -> [DetailLevel]? {
    guard let s else { return nil }
    if s.isEmpty { return [] }
    return s.split(separator: ",").compactMap { DetailLevel(rawValue: String($0)) }
}
if let ds = parseDetails(nextValue("--usdz")) { options.usdzDetails = ds }
let objReq = flagWithOptionalDetail("--obj")
if objReq.present {
    options.objEnabled = true
    if let d = objReq.detail { options.objDetail = d }
}
let entityReq = flagWithOptionalDetail("--entity")
if entityReq.present {
    options.entityEnabled = true
    if let d = entityReq.detail { options.entityDetail = d }
}
if takeFlag("--poses") { options.posesEnabled = true }
if takeFlag("--pointcloud") { options.pointCloudEnabled = true }
if takeFlag("--bounds") { options.boundsEnabled = true }
if takeFlag("--no-bounds") { options.boundsEnabled = false }

// Geometry flags
if let v = nextValue("--crop"), let c = ReconCLIParse.crop(v) { options.cropEnabled = true; options.crop = c }
if let v = nextValue("--scale"), let s = Double(v) { options.scale = s }
if let v = nextValue("--rotate"), let v3 = ReconCLIParse.vec3(v) { options.rotationDeg = v3 }
if let v = nextValue("--translate"), let v3 = ReconCLIParse.vec3(v) { options.translation = v3 }
var stallTimeout: TimeInterval = 240
if let v = nextValue("--timeout"), let t = Double(v), t > 0 { stallTimeout = t }

if !args.isEmpty { fputs("unknown args: \(args)\n", stderr); exit(1) }

// Pre-flight warnings for requests known-broken on this OS build.
if options.objEnabled {
    print("[!] warning: OBJ-directory output is known-broken on macOS 27.3 (invalidOutput) and can take down the whole batch — successful sibling requests may be lost.")
}
if options.entityEnabled {
    print("[!] warning: modelEntity requests hang on macOS 27.3 (never complete); the stall watchdog (--timeout \(Int(stallTimeout))s) will cancel the run.")
}

guard ReconRunner.isSupported else {
    fputs("error: PhotogrammetrySession.isSupported == false on this machine (needs Apple Silicon or ray-tracing GPU)\n", stderr)
    exit(2)
}

let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("recon-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

let runner = ReconRunner()

signal(SIGINT) { _ in
    print("\ninterrupted")
    exit(130)
}

enum ReconCLIParse {
    static func vec3(_ s: String) -> SIMD3<Double>? {
        let p = s.split(separator: ",").compactMap { Double($0) }
        guard p.count == 3 else { return nil }
        return SIMD3<Double>(p[0], p[1], p[2])
    }
    static func crop(_ s: String) -> CropBox? {
        let p = s.split(separator: ",").compactMap { Double($0) }
        guard p.count == 6 else { return nil }
        var c = CropBox()
        c.center = SIMD3<Double>(p[0], p[1], p[2])
        c.extents = SIMD3<Double>(p[3], p[4], p[5])
        return c
    }
}

let sem = DispatchSemaphore(value: 0)
var failure: Error?
var sawCancel = false
var lastPct: [String: Double] = [:]
var lastStage: String? = ""

Task {
    do {
        let root = try InputResolver.materialize(inputURL, into: workDir) { print($0) }
        let (imagesDir, count) = try InputResolver.findImagesDir(in: root)
        print("Input: \(imagesDir.path) (\(count) images)")
        print("Output: \(output.path)")
        try await runner.run(input: imagesDir, output: output, options: options, stallTimeout: stallTimeout) { event in
            switch event {
            case .log(let s): print("[i] \(s)")
            case .warning(let s): print("[!] \(s)")
            case .progress(let label, let f):
                let prev = lastPct[label] ?? -1
                if abs(f - prev) >= 0.05 || f >= 1.0 {
                    lastPct[label] = f
                    print(String(format: "[…] %@ %.0f%%", label, f * 100))
                }
            case .stage(let stage, let eta):
                guard let stage else { break }
                guard stage != lastStage else { break }
                lastStage = stage
                var line = "[stage] \(stage)"
                if let eta { line += String(format: ", ETA %.0fs", eta) }
                print(line)
            case .artifact(let label, let url): print("[✔] \(label): \(url.path)")
            case .entity: print("[✔] modelEntity delivered")
            case .finished: break
            case .cancelled: sawCancel = true
            }
        }
    } catch {
        failure = error
    }
    sem.signal()
}

sem.wait()
if let failure {
    fputs("error: \(failure.localizedDescription)\n", stderr)
    exit(sawCancel ? 3 : 1)
}
print("Done. Output in \(output.path)")
