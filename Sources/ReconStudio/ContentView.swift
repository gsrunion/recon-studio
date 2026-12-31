import SwiftUI
import UniformTypeIdentifiers
import ReconKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                runPanel
                    .frame(minWidth: 330, idealWidth: 360, maxWidth: 430)
                ScrollView {
                    OptionsView()
                        .padding(14)
                }
                .frame(minWidth: 360, idealWidth: 420, maxWidth: 520)
                PreviewView()
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.85))
            }
            Divider()
            logPane
                .frame(height: 180)
        }
        .frame(minWidth: 1150, minHeight: 720)
        .overlay(dropTargeted ? dropOverlay : nil)
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.setInput(url) }
            }
            return true
        }
    }

    private var dropOverlay: some View {
        ZStack {
            Color.accentColor.opacity(0.12).ignoresSafeArea()
            Text("Drop a zip or folder of images")
                .font(.title.bold())
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    // MARK: Left column

    private var runPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            GroupBox("Input") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: inputIcon)
                        if let url = model.inputURL {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent).font(.headline).lineLimit(1)
                                if let note = model.inputNote {
                                    Text(note).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text("Drop a zip / folder here").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Choose…") { model.chooseInput() }
                    }
                }
                .padding(4)
            }

            GroupBox("Output") {
                HStack {
                    TextField("output folder", text: outputBinding)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { model.chooseOutput() }
                }
                .padding(4)
            }

            HStack(spacing: 10) {
                Button {
                    model.run()
                } label: {
                    Label("Reconstruct", systemImage: "cube.badge.arrow.down")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canRun)
                if model.isRunning {
                    Button("Cancel") { model.cancelRun() }
                }
            }

            if let stage = model.stageText {
                Label("Stage: \(stage)", systemImage: "gearshape.2")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !model.progress.isEmpty {
                GroupBox("Requests") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.progress.keys.sorted(), id: \.self) { label in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(label).font(.caption.monospaced())
                                    Spacer()
                                    Text("\(Int((model.progress[label] ?? 0) * 100))%")
                                        .font(.caption.monospacedDigit())
                                }
                                ProgressView(value: model.progress[label] ?? 0)
                                    .progressViewStyle(.linear)
                            }
                        }
                    }
                    .padding(6)
                }
            }

            if !model.artifacts.isEmpty {
                GroupBox("Artifacts") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.artifacts, id: \.self) { url in
                            HStack {
                                Image(systemName: "doc.badge.gearshape")
                                Text(url.lastPathComponent)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Button("Reveal") {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }.controlSize(.small)
                                Button("Open") {
                                    NSWorkspace.shared.open(url)
                                }.controlSize(.small)
                            }
                        }
                    }
                    .padding(6)
                }
            }

            Spacer()
        }
        .padding(12)
    }

    private var inputIcon: String {
        guard let url = model.inputURL else { return "tray" }
        return url.pathExtension.lowercased() == "zip" ? "doc.zipper" : "photo.stack"
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recon Studio")
                .font(.title2.bold())
            if AppModel.supported {
                Text("Object Capture supported · \(AppModel.limits)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("PhotogrammetrySession is NOT supported on this hardware", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var outputBinding: Binding<String> {
        Binding(
            get: { model.outputURL?.path ?? "" },
            set: { model.outputURL = $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        )
    }

    // MARK: Log pane

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Log").font(.headline).padding(.horizontal, 10)
                Spacer()
                Button("Clear") { model.logs = [] }.controlSize(.small).padding(.trailing, 10)
            }
            .padding(.vertical, 4)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(model.logs) { line in
                            Text(line.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(for: line.kind))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.logs.count) {
                    if let last = model.logs.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func color(for kind: LogLine.Kind) -> Color {
        switch kind {
        case .info: return .primary
        case .warn: return .orange
        case .ok: return .green
        }
    }
}
