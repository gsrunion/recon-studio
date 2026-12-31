import Foundation

public enum DiscoveryError: LocalizedError {
    case notFound(String)
    case unzipFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let m): return m
        case .unzipFailed(let m): return "unzip failed: \(m)"
        }
    }
}

public enum InputResolver {
    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"]

    /// If `url` is a zip, extract it into `workDir` and return the extracted root.
    /// Otherwise return the url itself.
    public static func materialize(_ url: URL, into workDir: URL, log: (String) -> Void = { _ in }) throws -> URL {
        if url.pathExtension.lowercased() == "zip" {
            let dest = workDir.appendingPathComponent("unzip-\(url.deletingPathExtension().lastPathComponent)-\(Int(Date().timeIntervalSince1970))")
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            log("Unzipping \(url.lastPathComponent) …")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", "--sequesterRsrc", url.path, dest.path]
            let err = Pipe()
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(p.terminationStatus)"
                throw DiscoveryError.unzipFailed(msg)
            }
            return dest
        }
        return url
    }

    /// Find the directory that actually holds the images (handles `foo/images`, COLMAP sets, etc).
    /// Returns (directory, imageCount).
    public static func findImagesDir(in root: URL) throws -> (URL, Int) {
        let fm = FileManager.default
        guard var enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else {
            throw DiscoveryError.notFound("cannot enumerate \(root.path)")
        }
        var counts: [String: Int] = [:]
        var total = 0
        for case let fileURL as URL in enumerator {
            guard imageExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
            total += 1
            let dir = fileURL.deletingLastPathComponent().path
            counts[dir, default: 0] += 1
        }
        guard let best = counts.max(by: { $0.value < $1.value }) else {
            throw DiscoveryError.notFound("no image files (jpg/png/heic/tiff) found under \(root.path)")
        }
        _ = total
        return (URL(fileURLWithPath: best.key), best.value)
    }
}
