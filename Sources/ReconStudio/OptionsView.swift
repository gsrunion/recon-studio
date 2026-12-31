import SwiftUI
import ReconKit

// MARK: - Reusable vector field

struct Vec3Field: View {
    let label: String
    @Binding var value: SIMD3<Double>

    var body: some View {
        HStack(spacing: 6) {
            Text(label).frame(width: 78, alignment: .leading)
            field(\.x, "x")
            field(\.y, "y")
            field(\.z, "z")
        }
    }

    private func field(_ kp: WritableKeyPath<SIMD3<Double>, Double>, _ tag: String) -> some View {
        HStack(spacing: 2) {
            Text(tag).font(.caption2).foregroundStyle(.secondary)
            TextField(tag, value: Binding(get: { value[keyPath: kp] },
                                          set: { value[keyPath: kp] = $0 }),
                      format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 52)
        }
    }
}

// MARK: - Options form: every PhotogrammetrySession lever

struct OptionsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            configurationSection
            customDetailSection
            requestsSection
            geometrySection
        }
    }

    private var configurationSection: some View {
        GroupBox("Session — Configuration") {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("featureSensitivity")
                    Picker("", selection: $model.options.featureSensitivity) {
                        Text("normal").tag(FeatureSensitivity.normal)
                        Text("high — more landmarks, slower").tag(FeatureSensitivity.high)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("sampleOrdering")
                    Picker("", selection: $model.options.sampleOrdering) {
                        Text("unordered").tag(SampleOrdering.unordered)
                        Text("sequential — neighbors adjacent").tag(SampleOrdering.sequential)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("meshPrimitive")
                    Picker("", selection: $model.options.meshPrimitive) {
                        Text("triangle").tag(MeshPrimitive.triangle)
                        Text("quad — DCC-friendly").tag(MeshPrimitive.quad)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("checkpointDir")
                    Picker("", selection: $model.options.checkpointMode) {
                        Text("none").tag(CheckpointMode.none)
                        Text("auto (fresh per run)").tag(CheckpointMode.auto)
                        Text("custom…").tag(CheckpointMode.custom(path: ""))
                    }.labelsHidden()
                }
                if case .custom = model.options.checkpointMode {
                    GridRow {
                        Text("")
                        TextField("checkpoint directory (must be empty)", text: checkpointPathBinding)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                GridRow {
                    Toggle("isObjectMaskingEnabled", isOn: $model.options.objectMaskingEnabled)
                    Toggle("ignoreBoundingBox", isOn: $model.options.ignoreBoundingBox)
                }
                .help("Masking honors per-sample object masks; ignoreBoundingBox returns all estimable geometry")
            }
            .padding(8)
        }
    }

    private var checkpointPathBinding: Binding<String> {
        Binding(
            get: {
                if case .custom(let p) = model.options.checkpointMode { return p }
                return ""
            },
            set: { model.options.checkpointMode = .custom(path: $0) }
        )
    }

    private var customDetailSection: some View {
        GroupBox("Custom detail spec — used when a request uses .custom") {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("maxPolygons")
                    TextField("", value: $model.options.customDetail.maximumPolygonCount, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("textureDim")
                    Picker("", selection: $model.options.customDetail.textureDimension) {
                        ForEach(TextureDimension.allCases, id: \.self) { d in
                            Text(d.rawValue).tag(d)
                        }
                    }.labelsHidden()
                }
                GridRow {
                    Text("textureMaps")
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle("diffuseColor", isOn: $model.options.customDetail.textureMaps.diffuse)
                        Toggle("normal", isOn: $model.options.customDetail.textureMaps.normal)
                        Toggle("ambientOcclusion", isOn: $model.options.customDetail.textureMaps.ambientOcclusion)
                        Toggle("roughness", isOn: $model.options.customDetail.textureMaps.roughness)
                        Toggle("displacement", isOn: $model.options.customDetail.textureMaps.displacement)
                    }
                }
                GridRow {
                    Text("textureFormat")
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("", selection: textureFormatSelection) {
                            Text("PNG").tag(true)
                            Text("JPEG").tag(false)
                        }.labelsHidden().pickerStyle(.segmented)
                        if case .jpeg(let q) = model.options.customDetail.textureFormat {
                            HStack {
                                Slider(value: qualityBinding, in: 0...1)
                                Text(String(format: "%.2f", q)).font(.caption.monospacedDigit())
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private var textureFormatSelection: Binding<Bool> {
        Binding(
            get: { if case .png = model.options.customDetail.textureFormat { return true }; return false },
            set: { model.options.customDetail.textureFormat = $0 ? .png : .jpeg(quality: 0.8) }
        )
    }

    private var qualityBinding: Binding<Double> {
        Binding(
            get: { if case .jpeg(let q) = model.options.customDetail.textureFormat { return q }; return 0.8 },
            set: { model.options.customDetail.textureFormat = .jpeg(quality: $0) }
        )
    }

    private var requestsSection: some View {
        GroupBox("Requests — batched into one process() call") {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("USDZ modelFile outputs").font(.headline)
                    ForEach(DetailLevel.allCases, id: \.self) { d in
                        Toggle(d.label, isOn: detailBinding(d))
                            .padding(.leading, 12)
                    }
                    Text("preview <25k tris · reduced <50k · medium <100k · full <250k · raw ≤30M (export only) · custom below")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Divider()
                Toggle("OBJ + texture maps (directory output)", isOn: $model.options.objEnabled)
                if model.options.objEnabled {
                    Label("Known-broken on macOS 27.3 (invalidOutput) — can take down the whole batch", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .padding(.leading, 12)
                    Picker("OBJ detail", selection: $model.options.objDetail) {
                        ForEach(DetailLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .padding(.leading, 12)
                }
                Toggle("modelEntity (in-memory, Preview tab)", isOn: $model.options.entityEnabled)
                if model.options.entityEnabled {
                    Label("Hangs on macOS 27.3 (never completes) — the stall watchdog will cancel the run", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .padding(.leading, 12)
                    Picker("entity detail", selection: $model.options.entityDetail) {
                        ForEach(DetailLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .padding(.leading, 12)
                }
                Divider()
                Toggle("bounds → bounds.json", isOn: $model.options.boundsEnabled)
                Toggle("pointCloud → pointcloud.ply", isOn: $model.options.pointCloudEnabled)
                Toggle("poses → poses.json (estimated cameras + intrinsics)", isOn: $model.options.posesEnabled)
            }
            .padding(8)
        }
    }

    private func detailBinding(_ d: DetailLevel) -> Binding<Bool> {
        Binding(
            get: { model.options.usdzDetails.contains(d) },
            set: { on in
                if on { model.options.usdzDetails.append(d) }
                else { model.options.usdzDetails.removeAll { $0 == d } }
            }
        )
    }

    private var geometrySection: some View {
        GroupBox("Geometry — Request.Geometry (crop volume + root transform)") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("crop capture volume", isOn: $model.options.cropEnabled)
                if model.options.cropEnabled {
                    Vec3Field(label: "crop center", value: $model.options.crop.center)
                    Vec3Field(label: "crop extents", value: $model.options.crop.extents)
                    Text("Crops unwanted geometry (pedestals, ground) before final bake. Run a .bounds request first to see the estimated volume.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Divider()
                HStack {
                    Text("scale").frame(width: 78, alignment: .leading)
                    TextField("scale", value: $model.options.scale, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
                Vec3Field(label: "rotate °", value: $model.options.rotationDeg)
                Vec3Field(label: "translate", value: $model.options.translation)
            }
            .padding(8)
        }
    }
}
