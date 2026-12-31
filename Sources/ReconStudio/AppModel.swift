import SwiftUI
import RealityKit
import ReconKit

enum RunState: Equatable {
    case idle, running, done, failed(String)
}

struct LogLine: Identifiable {
    enum Kind { case info, warn, ok }
    let id = UUID()
    let kind: Kind
    let text: String
}

@MainActor
final class AppModel: ObservableObject {
    @Published var options = ReconOptions()
    @Published var inputURL: URL?
    @Published var resolvedInput: URL?
    @Published var inputNote: String?
    @Published var outputURL: URL?
    @Published var state: RunState = .idle
    @Published var logs: [LogLine] = []
    @Published var progress: [String: Double] = [:]
    @Published var stageText: String?
    @Published var entity: ModelEntity?
    @Published var artifacts: [URL] = []

    private var runner: ReconRunner?
    private var resolveTask: Task<Void, Never>?

    static let supported = ReconRunner.isSupported
    static let limits = ReconRunner.limitsDescription()

    var isRunning: Bool { state == .running }
    var canRun: Bool { resolvedInput != nil && outputURL != nil && !isRunning && Self.supported }

    // MARK: Input

    func setInput(_ url: URL) {
        inputURL = url
        resolvedInput = nil
        inputNote = "Scanning…"
        if outputURL == nil {
            outputURL = url.deletingPathExtension().appendingPathExtension("recon")
        }
        resolveTask?.cancel()
        resolveTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let work = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recon-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let root = try InputResolver.materialize(url, into: work)
                let (dir, count) = try InputResolver.findImagesDir(in: root)
                await MainActor.run {
                    self?.resolvedInput = dir
                    self?.inputNote = "\(count) images in \(dir.lastPathComponent)"
                }
            } catch {
                await MainActor.run {
                    self?.resolvedInput = nil
                    self?.inputNote = "✗ \(error.localizedDescription)"
                }
            }
        }
    }

    func chooseInput() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = []
        panel.message = "Choose a zip of images or a folder of images"
        if panel.runModal() == .OK, let url = panel.url { setInput(url) }
    }

    func chooseOutput() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Choose output folder"
        if panel.runModal() == .OK, let url = panel.url { outputURL = url }
    }

    // MARK: Run

    func run() {
        guard let input = resolvedInput, let output = outputURL else { return }
        state = .running
        progress = [:]
        artifacts = []
        entity = nil
        stageText = nil
        addLog("Starting reconstruction: \(input.path) → \(output.path)", .ok)
        let runner = ReconRunner()
        self.runner = runner
        let opts = options
        Task {
            do {
                try await runner.run(input: input, output: output, options: opts) { event in
                    Task { @MainActor in self.apply(event) }
                }
                if case .running = state { state = .done }
            } catch {
                addLog("ERROR: \(error.localizedDescription)", .warn)
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancelRun() { runner?.cancel() }

    private func apply(_ event: ReconEvent) {
        switch event {
        case .log(let s): addLog(s, .info)
        case .warning(let s): addLog(s, .warn)
        case .progress(let label, let f): progress[label] = f
        case .stage(let stage, let eta):
            var line = stage ?? "…"
            if let eta { line += String(format: " · ETA %.0f s", eta) }
            stageText = line
        case .artifact(let label, let url):
            addLog("Artifact [\(label)]: \(url.path)", .ok)
            artifacts.append(url)
        case .entity(let e):
            entity = e
            addLog("modelEntity delivered (see Preview tab)", .ok)
        case .finished:
            stageText = nil
            state = .done
        case .cancelled:
            stageText = nil
            state = .idle
        }
    }

    private func addLog(_ text: String, _ kind: LogLine.Kind) {
        logs.append(LogLine(kind: kind, text: text))
        if logs.count > 800 { logs.removeFirst(logs.count - 800) }
    }
}
