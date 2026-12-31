import SwiftUI
import RealityKit

struct PreviewView: View {
    @EnvironmentObject var model: AppModel
    @State private var root = Entity()

    var body: some View {
        VStack(spacing: 0) {
            RealityView { content in
                content.camera = .virtual
                content.add(root)
                let light = DirectionalLight()
                light.light.intensity = 5000
                light.look(at: .zero, from: [2, 3, 2], relativeTo: nil)
                root.addChild(light)
            } update: { content in
                syncModel(&content)
            }
            .realityViewCameraControls(.orbit)
            .overlay(alignment: .topLeading) {
                if model.entity == nil {
                    Text("Enable the modelEntity request and run to preview here")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            }

            HStack {
                Text("Preview — drag to orbit, scroll/pinch to zoom")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(8)
        }
    }

    private func syncModel(_ content: inout RealityViewCameraContent) {
        root.children.filter { $0.name == "model" }.forEach { $0.removeFromParent() }
        guard let entity = model.entity else { content.cameraTarget = nil; return }
        let b = entity.visualBounds(recursive: true, relativeTo: nil)
        let maxDim = max(b.extents.x, max(b.extents.y, b.extents.z))
        let s: Float = maxDim > 0 ? 1.0 / maxDim : 1
        entity.name = "model"
        entity.transform = Transform(
            scale: SIMD3<Float>(repeating: s),
            rotation: simd_quatf(angle: 0, axis: [0, 1, 0]),
            translation: -b.center * s)
        root.addChild(entity)
        content.cameraTarget = entity
    }
}
