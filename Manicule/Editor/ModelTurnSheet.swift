import SceneKit
import SwiftUI

/// Turns a Wolfram 3D plot: a drag across turns it round its upright axis, a drag up or down tips it. Done keeps the
/// view for the page, as one undo step.
struct ModelTurnSheet: View {
    let model: WolframModel
    let assets: URL
    let done: (WolframModel.View) -> Void
    @State private var view: WolframModel.View
    @State private var dragStart: WolframModel.View?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    init(model: WolframModel, assets: URL, done: @escaping (WolframModel.View) -> Void) {
        self.model = model
        self.assets = assets
        self.done = done
        _view = State(initialValue: model.view)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: Space.x4) {
                if let mesh = ModelArt.mesh(assets.appending(path: model.file)) {
                    ModelSceneView(mesh: mesh, view: view, onDark: scheme == .dark)
                        .id(scheme)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            let start = dragStart ?? view
                            dragStart = start
                            view = start.dragged(dx: drag.translation.width, dy: drag.translation.height)
                        }.onEnded { _ in dragStart = nil })
                        .accessibilityElement()
                        .accessibilityLabel(Text("3D plot, \(mesh.spoken)"))
                        .accessibilityValue(Text("Seen from \(Int(view.azimuth.rounded())) degrees round and \(Int(view.elevation.rounded())) degrees up"))
                        .accessibilityAdjustableAction { direction in
                            view = view.dragged(dx: direction == .increment ? -37.5 : 37.5, dy: 0)
                        }
                        .accessibilityIdentifier("model.turn")
                } else {
                    ContentUnavailableView("The 3D Plot Can't Be Read", systemImage: "cube.transparent",
                                           description: Text("Run its Wolfram code again to make it anew."))
                }
                HStack {
                    Text("Drag to turn it.")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                    Spacer()
                    Button("Wolfram's View") { view = .standard }
                        .buttonStyle(.manicule(.secondary, compact: true))
                        .disabled(view == .standard)
                        .accessibilityIdentifier("model.reset")
                }
            }
            .padding(Space.x5)
            .background(Color.surface)
            .navigationTitle("Turn 3D Plot")
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                CancelToolbarItem { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if view != model.view { done(view) }
                        dismiss()
                    }
                    .buttonStyle(.manicule(.primary, inBar: true))
                    .accessibilityIdentifier("model.done")
                }
                .boardBackground()
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Color.surface)
    }
}

/// A Wolfram model drawn live by SceneKit, seen from `view`.
private struct ModelSceneView: UIViewRepresentable {
    let mesh: WolframMesh
    let view: WolframModel.View
    let onDark: Bool

    func makeUIView(context: Context) -> FramedSceneView {
        let built = ModelScene(mesh: mesh, view: view, onDark: onDark, aspect: 1)
        let sceneView = FramedSceneView(frame: .zero, options: nil)
        sceneView.backgroundColor = .clear
        sceneView.antialiasingMode = .multisampling4X
        sceneView.scene = built.scene
        sceneView.pointOfView = built.camera
        sceneView.autoenablesDefaultLighting = false
        sceneView.model = built
        sceneView.isAccessibilityElement = false
        return sceneView
    }

    func updateUIView(_ sceneView: FramedSceneView, context: Context) {
        sceneView.show(view)
    }
}

/// Keeps the model framed to the view's own proportions as it is laid out.
private final class FramedSceneView: SCNView {
    var model: ModelScene?

    func show(_ view: WolframModel.View) {
        model?.show(view, aspect: bounds.height > 0 ? bounds.width / bounds.height : 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let model { show(model.view) }
    }
}
