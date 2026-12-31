import Foundation
import RealityKit
import simd

// MARK: - Codable option mirrors of the PhotogrammetrySession API surface

public enum DetailLevel: String, Codable, CaseIterable, Comparable {
    case preview, reduced, medium, full, raw, custom

    public var label: String { rawValue.capitalized }

    private var rank: Int {
        switch self {
        case .preview: return 0
        case .reduced: return 1
        case .medium: return 2
        case .full: return 3
        case .raw, .custom: return 4
        }
    }
    public static func < (l: DetailLevel, r: DetailLevel) -> Bool { l.rank < r.rank }

    var detail: PhotogrammetrySession.Request.Detail {
        switch self {
        case .preview: return .preview
        case .reduced: return .reduced
        case .medium: return .medium
        case .full: return .full
        case .raw: return .raw
        case .custom: return .custom
        }
    }
}

public enum FeatureSensitivity: String, Codable, CaseIterable {
    case normal, high
    var value: PhotogrammetrySession.Configuration.FeatureSensitivity {
        switch self { case .normal: return .normal; case .high: return .high }
    }
}

public enum SampleOrdering: String, Codable, CaseIterable {
    case unordered, sequential
    var value: PhotogrammetrySession.Configuration.SampleOrdering {
        switch self { case .unordered: return .unordered; case .sequential: return .sequential }
    }
}

public enum MeshPrimitive: String, Codable, CaseIterable {
    case triangle, quad
    var value: PhotogrammetrySession.Configuration.MeshPrimitive {
        switch self { case .triangle: return .triangle; case .quad: return .quad }
    }
}

public enum TextureDimension: String, Codable, CaseIterable {
    case dim1k = "1k", dim2k = "2k", dim4k = "4k", dim8k = "8k", dim16k = "16k"
    var value: PhotogrammetrySession.Configuration.CustomDetailSpecification.TextureDimension {
        switch self {
        case .dim1k: return .oneK
        case .dim2k: return .twoK
        case .dim4k: return .fourK
        case .dim8k: return .eightK
        case .dim16k: return .sixteenK
        }
    }
}

public struct TextureMapSet: Codable, Equatable {
    public var diffuse = true
    public var normal = true
    public var ambientOcclusion = true
    public var roughness = false
    public var displacement = false

    public static let all = TextureMapSet(diffuse: true, normal: true, ambientOcclusion: true,
                                          roughness: true, displacement: true)
    public static let none = TextureMapSet(diffuse: false, normal: false, ambientOcclusion: false,
                                           roughness: false, displacement: false)

    var value: PhotogrammetrySession.Configuration.CustomDetailSpecification.TextureMapOutputs {
        var v: PhotogrammetrySession.Configuration.CustomDetailSpecification.TextureMapOutputs = []
        if diffuse { v.insert(.diffuseColor) }
        if normal { v.insert(.normal) }
        if ambientOcclusion { v.insert(.ambientOcclusion) }
        if roughness { v.insert(.roughness) }
        if displacement { v.insert(.displacement) }
        return v
    }
}

public enum TextureFormat: Codable, Equatable {
    case png
    case jpeg(quality: Double)

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let f = TextureFormat.parse(s) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "expected 'png' or 'jpeg[:quality]', got \(s)"))
        }
        self = f
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(display)
    }

    public static func parse(_ s: String) -> TextureFormat? {
        if s.lowercased() == "png" { return .png }
        let parts = s.lowercased().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.first == "jpeg" || parts.first == "jpg" {
            let q = parts.count > 1 ? (Double(parts[1]) ?? 0.8) : 0.8
            return .jpeg(quality: min(max(q, 0), 1))
        }
        return nil
    }
    public var display: String {
        switch self { case .png: return "png"; case .jpeg(let q): return "jpeg:\(q)" }
    }
}

public enum CheckpointMode: Codable, Equatable, Hashable {
    case none
    case auto
    case custom(path: String)

    private enum CodingKeys: String, CodingKey { case mode, path }

    public init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            switch s { case "none": self = .none; case "auto": self = .auto; default: self = .custom(path: s) }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .mode) {
        case "none": self = .none
        case "auto": self = .auto
        default: self = .custom(path: try c.decode(String.self, forKey: .path))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none: try c.encode("none", forKey: .mode)
        case .auto: try c.encode("auto", forKey: .mode)
        case .custom(let p): try c.encode("custom", forKey: .mode); try c.encode(p, forKey: .path)
        }
    }
}

public struct CropBox: Codable, Equatable {
    public var center = SIMD3<Double>.zero
    public var extents = SIMD3<Double>.one
    public init() {}
}

public struct CustomDetail: Codable, Equatable {
    public var maximumPolygonCount: UInt = 300_000
    public var textureDimension: TextureDimension = .dim4k
    public var textureMaps = TextureMapSet.all
    public var textureFormat: TextureFormat = .jpeg(quality: 0.8)
    public init() {}
}

public struct ReconOptions: Codable, Equatable {
    // MARK: Configuration knobs
    public var featureSensitivity: FeatureSensitivity = .normal
    public var sampleOrdering: SampleOrdering = .unordered
    public var objectMaskingEnabled = false
    public var ignoreBoundingBox = false
    public var checkpointMode: CheckpointMode = .auto
    public var meshPrimitive: MeshPrimitive = .triangle
    public var customDetail = CustomDetail()

    // MARK: Requests
    public var usdzDetails: [DetailLevel] = [.reduced]
    public var objEnabled = false
    public var objDetail: DetailLevel = .medium
    public var entityEnabled = false
    public var entityDetail: DetailLevel = .reduced
    public var boundsEnabled = true
    public var pointCloudEnabled = false
    public var posesEnabled = false

    // MARK: Request.Geometry
    public var cropEnabled = false
    public var crop = CropBox()
    public var scale: Double = 1
    public var rotationDeg = SIMD3<Double>.zero   // x,y,z euler, degrees
    public var translation = SIMD3<Double>.zero

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        featureSensitivity = try c.decodeIfPresent(FeatureSensitivity.self, forKey: .featureSensitivity) ?? featureSensitivity
        sampleOrdering = try c.decodeIfPresent(SampleOrdering.self, forKey: .sampleOrdering) ?? sampleOrdering
        objectMaskingEnabled = try c.decodeIfPresent(Bool.self, forKey: .objectMaskingEnabled) ?? objectMaskingEnabled
        ignoreBoundingBox = try c.decodeIfPresent(Bool.self, forKey: .ignoreBoundingBox) ?? ignoreBoundingBox
        checkpointMode = try c.decodeIfPresent(CheckpointMode.self, forKey: .checkpointMode) ?? checkpointMode
        meshPrimitive = try c.decodeIfPresent(MeshPrimitive.self, forKey: .meshPrimitive) ?? meshPrimitive
        customDetail = try c.decodeIfPresent(CustomDetail.self, forKey: .customDetail) ?? customDetail
        usdzDetails = try c.decodeIfPresent([DetailLevel].self, forKey: .usdzDetails) ?? usdzDetails
        objEnabled = try c.decodeIfPresent(Bool.self, forKey: .objEnabled) ?? objEnabled
        objDetail = try c.decodeIfPresent(DetailLevel.self, forKey: .objDetail) ?? objDetail
        entityEnabled = try c.decodeIfPresent(Bool.self, forKey: .entityEnabled) ?? entityEnabled
        entityDetail = try c.decodeIfPresent(DetailLevel.self, forKey: .entityDetail) ?? entityDetail
        boundsEnabled = try c.decodeIfPresent(Bool.self, forKey: .boundsEnabled) ?? boundsEnabled
        pointCloudEnabled = try c.decodeIfPresent(Bool.self, forKey: .pointCloudEnabled) ?? pointCloudEnabled
        posesEnabled = try c.decodeIfPresent(Bool.self, forKey: .posesEnabled) ?? posesEnabled
        cropEnabled = try c.decodeIfPresent(Bool.self, forKey: .cropEnabled) ?? cropEnabled
        crop = try c.decodeIfPresent(CropBox.self, forKey: .crop) ?? crop
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? scale
        rotationDeg = try c.decodeIfPresent(SIMD3<Double>.self, forKey: .rotationDeg) ?? rotationDeg
        translation = try c.decodeIfPresent(SIMD3<Double>.self, forKey: .translation) ?? translation
    }

    // MARK: - Mapping to the real API

    func makeConfiguration(outputDir: URL) -> PhotogrammetrySession.Configuration {
        var c = PhotogrammetrySession.Configuration()
        c.featureSensitivity = featureSensitivity.value
        c.sampleOrdering = sampleOrdering.value
        c.isObjectMaskingEnabled = objectMaskingEnabled
        c.ignoreBoundingBox = ignoreBoundingBox
        c.meshPrimitive = meshPrimitive.value
        switch checkpointMode {
        case .none:
            break
        case .auto:
            let dir = outputDir.appendingPathComponent(".checkpoints-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            c.checkpointDirectory = dir
        case .custom(let path):
            let dir = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            c.checkpointDirectory = dir
        }
        var spec = PhotogrammetrySession.Configuration.CustomDetailSpecification()
        spec.maximumPolygonCount = customDetail.maximumPolygonCount
        spec.maximumTextureDimension = customDetail.textureDimension.value
        spec.outputTextureMaps = customDetail.textureMaps.value
        switch customDetail.textureFormat {
        case .png: spec.textureFormat = .png
        case .jpeg(let q): spec.textureFormat = .jpeg(compressionQuality: Float(q))
        }
        c.customDetailSpecification = spec
        return c
    }

    func makeGeometry() -> PhotogrammetrySession.Request.Geometry? {
        let hasTransform = scale != 1 || rotationDeg != .zero || translation != .zero
        guard cropEnabled || hasTransform else { return nil }
        var bbox = BoundingBox.empty
        if cropEnabled {
            let c = SIMD3<Float>(Float(crop.center.x), Float(crop.center.y), Float(crop.center.z))
            let e = SIMD3<Float>(Float(crop.extents.x), Float(crop.extents.y), Float(crop.extents.z))
            bbox = BoundingBox(min: c - e / 2, max: c + e / 2)
        }
        let q = ReconOptions.quaternion(fromEulerDeg: rotationDeg)
        let t = Transform(scale: SIMD3<Float>(repeating: Float(scale)), rotation: q,
                          translation: SIMD3<Float>(Float(translation.x), Float(translation.y), Float(translation.z)))
        return PhotogrammetrySession.Request.Geometry(bounds: bbox, transform: t)
    }

    static func quaternion(fromEulerDeg e: SIMD3<Double>) -> simd_quatf {
        let rx = simd_quatf(angle: Float(e.x) * .pi / 180, axis: [1, 0, 0])
        let ry = simd_quatf(angle: Float(e.y) * .pi / 180, axis: [0, 1, 0])
        let rz = simd_quatf(angle: Float(e.z) * .pi / 180, axis: [0, 0, 1])
        return rx * ry * rz
    }

    func makeRequests(outputDir: URL) -> [PhotogrammetrySession.Request] {
        let geo = makeGeometry()
        var reqs: [PhotogrammetrySession.Request] = []
        for d in usdzDetails {
            reqs.append(.modelFile(url: outputDir.appendingPathComponent("model-\(d.rawValue).usdz"),
                                   detail: d.detail, geometry: geo))
        }
        if objEnabled {
            reqs.append(.modelFile(url: outputDir.appendingPathComponent("obj-\(objDetail.rawValue)"),
                                   detail: objDetail.detail, geometry: geo))
        }
        if entityEnabled { reqs.append(.modelEntity(detail: entityDetail.detail, geometry: geo)) }
        if boundsEnabled { reqs.append(.bounds) }
        if pointCloudEnabled { reqs.append(.pointCloud) }
        if posesEnabled { reqs.append(.poses) }
        return reqs
    }
}

public func requestLabel(_ r: PhotogrammetrySession.Request) -> String {
    switch r {
    case .modelFile(let url, let detail, _):
        return url.pathExtension.lowercased() == "usdz" ? "USDZ (\(detail))" : "OBJ (\(detail))"
    case .modelEntity(let detail, _): return "modelEntity (\(detail))"
    case .bounds: return "bounds"
    case .pointCloud: return "pointCloud"
    case .poses: return "poses"
    @unknown default: return "request"
    }
}
