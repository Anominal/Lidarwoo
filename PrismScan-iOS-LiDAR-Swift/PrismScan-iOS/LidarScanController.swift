import Foundation
import SwiftUI
import ARKit
import RealityKit
import simd

struct LidarSpatialFilter {
    var focusCenter: SIMD3<Float>?
    var focusRadiusMeters: Float
    var excludeRoomSurfaces: Bool
    var excludeFurnitureSurfaces: Bool
}

@MainActor
final class LidarScanController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isScanning = false
    @Published var showMeshOverlay = true {
        didSet { updateDebugOverlay() }
    }
    @Published var triangleCount = 0
    @Published var filteredTriangleCount = 0
    @Published var vertexCount = 0
    @Published var anchorCount = 0

    // Spatial awareness controls for Room / Surface LiDAR mode
    @Published var focusCenter: SIMD3<Float>? = nil {
        didSet { updateFocusMarker() }
    }
    @Published var focusRadiusMeters: Float = 0.55 {
        didSet { updateFocusMarker() }
    }
    @Published var excludeRoomSurfaces: Bool = true
    @Published var excludeFurnitureSurfaces: Bool = false

    weak var arView: ARView?
    private var focusAnchorEntity: AnchorEntity?

    static var isLidarSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    var currentSpatialFilter: LidarSpatialFilter {
        LidarSpatialFilter(
            focusCenter: focusCenter,
            focusRadiusMeters: focusRadiusMeters,
            excludeRoomSurfaces: excludeRoomSurfaces,
            excludeFurnitureSurfaces: excludeFurnitureSurfaces
        )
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
        clearFocusTarget()
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        config.planeDetection = [.horizontal, .vertical]
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        triangleCount = 0
        filteredTriangleCount = 0
        vertexCount = 0
        anchorCount = 0
        isScanning = true
    }

    func handleTap(at location: CGPoint) {
        guard let arView else { return }
        let results = arView.raycast(from: location, allowing: .estimatedPlane, alignment: .any)
        if let first = results.first {
            let col = first.worldTransform.columns.3
            focusCenter = SIMD3<Float>(col.x, col.y, col.z)
        } else if let query = arView.makeRaycastQuery(from: location, allowing: .estimatedPlane, alignment: .any),
                  let first = arView.session.raycast(query).first {
            let col = first.worldTransform.columns.3
            focusCenter = SIMD3<Float>(col.x, col.y, col.z)
        }
    }

    func clearFocusTarget() {
        focusCenter = nil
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

    private func updateFocusMarker() {
        guard let arView else { return }
        if let existing = focusAnchorEntity {
            arView.scene.removeAnchor(existing)
            focusAnchorEntity = nil
        }

        guard let center = focusCenter else { return }

        let anchor = AnchorEntity(world: center)

        // Small solid center target dot
        let centerMesh = MeshResource.generateSphere(radius: 0.014)
        let centerMat = UnlitMaterial(color: .systemCyan)
        let centerEntity = ModelEntity(mesh: centerMesh, materials: [centerMat])
        anchor.addChild(centerEntity)

        // Subtle translucent crop-radius bounding sphere
        let boundaryMesh = MeshResource.generateSphere(radius: max(0.15, focusRadiusMeters))
        let boundaryMat = SimpleMaterial(
            color: UIColor.systemCyan.withAlphaComponent(0.14),
            isMetallic: false
        )
        let boundaryEntity = ModelEntity(mesh: boundaryMesh, materials: [boundaryMat])
        anchor.addChild(boundaryEntity)

        arView.scene.addAnchor(anchor)
        focusAnchorEntity = anchor
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let meshes = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        let chunkCount = meshes.count
        var tris = 0
        var verts = 0
        for anchor in meshes {
            tris += anchor.geometry.faces.count
            verts += anchor.geometry.vertices.count
        }
        Task { @MainActor in
            self.anchorCount = chunkCount
            self.triangleCount = tris
            self.vertexCount = verts
            self.filteredTriangleCount = LidarMeshExporter.estimateFilteredFaceCount(
                anchors: meshes,
                filter: self.currentSpatialFilter
            )
        }
    }
}

struct LidarARViewContainer: UIViewRepresentable {
    let controller: LidarScanController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        controller.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    final class Coordinator: NSObject {
        let controller: LidarScanController

        init(controller: LidarScanController) {
            self.controller = controller
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            Task { @MainActor in
                controller.handleTap(at: location)
            }
        }
    }
}
