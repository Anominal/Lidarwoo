import Foundation
import SwiftUI
import ARKit
import RealityKit

@MainActor
final class LidarScanController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isScanning = false
    @Published var showMeshOverlay = true {
        didSet { updateDebugOverlay() }
    }
    @Published var triangleCount = 0
    @Published var vertexCount = 0
    @Published var anchorCount = 0

    weak var arView: ARView?

    static var isLidarSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    func attach(to view: ARView) {
        self.arView = view
        view.session.delegate = self
        view.automaticallyConfigureSession = false
        view.environment.sceneUnderstanding.options.insert([.occlusion, .receivesLighting])
        updateDebugOverlay()
        startScanning()
    }

    func toggleScanning() {
        isScanning ? pauseScanning() : startScanning()
    }

    func startScanning() {
        guard let arView else { return }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        config.planeDetection = [.horizontal, .vertical]
        arView.session.run(config, options: [])
        isScanning = true
    }

    func pauseScanning() {
        arView?.session.pause()
        isScanning = false
    }

    func resetScan() {
        guard let arView else { return }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        config.planeDetection = [.horizontal, .vertical]
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        triangleCount = 0
        vertexCount = 0
        anchorCount = 0
        isScanning = true
    }

    func currentMeshAnchors() -> [ARMeshAnchor] {
        arView?.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
    }

    private func updateDebugOverlay() {
        guard let arView else { return }
        if showMeshOverlay {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let meshes = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        var tris = 0
        var verts = 0
        for anchor in meshes {
            tris += anchor.geometry.faces.count
            verts += anchor.geometry.vertices.count
        }
        Task { @MainActor in
            self.anchorCount = meshes.count
            self.triangleCount = tris
            self.vertexCount = verts
        }
    }
}

struct LidarARViewContainer: UIViewRepresentable {
    let controller: LidarScanController

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero)
        controller.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}
}
