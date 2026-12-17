import Foundation
import SwiftUI
import RealityKit
import SceneKit

@MainActor
final class ObjectCaptureController: ObservableObject {
    @Published var session: ObjectCaptureSession?
    @Published var isReconstructing = false
    @Published var reconstructionProgress: Double = 0.0
    @Published var completedModelURL: URL?
    @Published var modelStats: MeshInspectionStats = .empty
    @Published var errorMessage: String?

    /// High feature sensitivity extracts finer landmarks on thin walls & smooth small objects
    @Published var highFeatureSensitivity: Bool = true
    /// Area / Complex mode disables aggressive foreground masking for larger multi-part setups
    @Published var captureAreaMode: Bool = false
    /// Toggle live 3D point cloud inspection mid-capture to check for gaps on thin edges
    @Published var showPointCloudOverlay: Bool = false
    @Published var lastCapturedShotCount: Int = 0

    var modelTriangleCount: Int { modelStats.triangles }
    var modelVertexCount: Int { modelStats.vertices }

    private var stateMonitorTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?
    private var photogrammetrySession: PhotogrammetrySession?

    private var scanFolderURL: URL?
    private(set) var imagesDirURL: URL?
    private var checkpointsDirURL: URL?
    private var outputModelURL: URL?

    static var isSupported: Bool {
        ObjectCaptureSession.isSupported
    }

    func startNewSession() {
        guard ObjectCaptureSession.isSupported else {
            errorMessage = "Object Capture requires an iPhone 12 Pro or newer with LiDAR and iOS 17+."
            return
        }

        cancelAll()
        errorMessage = nil
        completedModelURL = nil
        modelStats = .empty
        reconstructionProgress = 0.0
        isReconstructing = false
        showPointCloudOverlay = false

        let fm = FileManager.default
        let scanRoot = fm.temporaryDirectory.appendingPathComponent("PrismScan_Obj_\(UUID().uuidString)", isDirectory: true)
        let imagesDir = scanRoot.appendingPathComponent("Images", isDirectory: true)
        let checkpointsDir = scanRoot.appendingPathComponent("Checkpoints", isDirectory: true)
        let outputURL = scanRoot.appendingPathComponent("PrismScan_Object.usdz")

        do {
            try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: checkpointsDir, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Could not create capture folder: \(error.localizedDescription)"
            return
        }

        self.scanFolderURL = scanRoot
        self.imagesDirURL = imagesDir
        self.checkpointsDirURL = checkpointsDir
        self.outputModelURL = outputURL

        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = checkpointsDir

        let newSession = ObjectCaptureSession()
        newSession.start(imagesDirectory: imagesDir, configuration: config)
        self.session = newSession

        stateMonitorTask = Task { [weak self] in
            for await newState in newSession.stateUpdates {
                guard let self, !Task.isCancelled else { break }
                switch newState {
                case .completed:
                    self.startReconstruction()
                case .failed(let error):
                    self.errorMessage = "Capture failed: \(error.localizedDescription)"
                default:
                    break
                }
            }
        }
    }

    func cancelAll() {
        stateMonitorTask?.cancel()
        stateMonitorTask = nil
        reconstructionTask?.cancel()
        reconstructionTask = nil

        session?.cancel()
        session = nil

        photogrammetrySession?.cancel()
        photogrammetrySession = nil
        isReconstructing = false
        showPointCloudOverlay = false
    }

    private func startReconstruction() {
        guard let imagesDir = imagesDirURL,
              let checkpointsDir = checkpointsDirURL,
              let outputURL = outputModelURL else {
            errorMessage = "Capture directories missing."
            return
        }

        // Release capture session first to free camera + GPU memory on iPhone
        lastCapturedShotCount = session?.numberOfShotsTaken ?? lastCapturedShotCount
        stateMonitorTask?.cancel()
        stateMonitorTask = nil
        session = nil
        showPointCloudOverlay = false

        isReconstructing = true
        reconstructionProgress = 0.0
        errorMessage = nil

        let useHighSensitivity = highFeatureSensitivity
        let useAreaMode = captureAreaMode

        reconstructionTask = Task { [weak self] in
            guard let self else { return }
            do {
                var photoConfig = PhotogrammetrySession.Configuration()
                photoConfig.checkpointDirectory = checkpointsDir
                photoConfig.isObjectMaskingEnabled = !useAreaMode
                photoConfig.featureSensitivity = useHighSensitivity ? .high : .normal
                photoConfig.sampleOrdering = .unordered

                let photoSession = try PhotogrammetrySession(
                    input: imagesDir,
                    configuration: photoConfig
                )
                self.photogrammetrySession = photoSession

                // On-device iOS photogrammetry uses .reduced detail for crisp isolated meshes
                let request = PhotogrammetrySession.Request.modelFile(
                    url: outputURL,
                    detail: .reduced
                )
                try photoSession.process(requests: [request])

                for try await output in photoSession.outputs {
                    if Task.isCancelled { break }
                    switch output {
                    case .requestProgress(_, let fraction):
                        self.reconstructionProgress = min(max(fraction, 0.0), 1.0)
                    case .requestComplete(_, let result):
                        if case .modelFile(let finalURL) = result {
                            let stats = LidarMeshExporter.inspectUSDZStats(at: finalURL)
                            self.modelStats = stats
                            self.completedModelURL = finalURL
                            self.reconstructionProgress = 1.0
                            self.isReconstructing = false
                        }
                    case .requestError(_, let error):
                        self.errorMessage = "3D build failed: \(error.localizedDescription)"
                        self.isReconstructing = false
                    case .processingCancelled:
                        self.isReconstructing = false
                    case .processingComplete:
                        if self.completedModelURL == nil && self.isReconstructing {
                            self.isReconstructing = false
                        }
                    default:
                        break
                    }
                }
            } catch {
                self.errorMessage = "3D reconstruction error: \(error.localizedDescription)"
                self.isReconstructing = false
            }
        }
    }
}

struct ObjectCaptureScannerView: View {
    @ObservedObject var controller: ObjectCaptureController
    var onOpenExport: () -> Void
    @State private var showPCKitSheet = false

    var body: some View {
        ZStack(alignment: .bottom) {
            if !ObjectCaptureController.isSupported {
                unsupportedView
            } else if controller.isReconstructing {
                reconstructingView
            } else if let modelURL = controller.completedModelURL {
                completedPreviewView(url: modelURL)
            } else if let session = controller.session {
                activeCaptureView(session: session)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .onAppear {
            if controller.session == nil && !controller.isReconstructing && controller.completedModelURL == nil {
                controller.startNewSession()
            }
        }
        .sheet(isPresented: $showPCKitSheet) {
            if let dir = controller.imagesDirURL {
                PCPhotoKitExportSheet(
                    imagesDirectory: dir,
                    photoCount: max(1, controller.lastCapturedShotCount)
                )
            }
        }
    }

    @ViewBuilder
    private func activeCaptureView(session: ObjectCaptureSession) -> some View {
        ZStack(alignment: .bottom) {
            if controller.showPointCloudOverlay && session.state == .capturing {
                ObjectCapturePointCloudView(session: session)
                    .background(Color(red: 0.05, green: 0.06, blue: 0.09))
                    .ignoresSafeArea()
            } else {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()
            }

            VStack(spacing: 10) {
                if let warning = feedbackBanner(for: session.feedback) {
                    Text(warning)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.yellow)
                        .clipShape(Capsule())
                }

                if let errorMessage = controller.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                // Bottom Action Deck
                VStack(spacing: 10) {
                    Text(instructionText(for: session))
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.86))
                        .multilineTextAlignment(.center)

                    captureButtons(for: session)
                }
                .padding(14)
                .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.93))
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
        }
    }

    @ViewBuilder
    private func captureButtons(for session: ObjectCaptureSession) -> some View {
        switch session.state {
        case .initializing:
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Initializing Object Capture...")
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)

        case .ready:
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Toggle("High Detail", isOn: $controller.highFeatureSensitivity)
                        .toggleStyle(.button)
                        .controlSize(.mini)
                        .font(.caption2.weight(.semibold))
                        .tint(.blue)

                    Toggle("Area / Complex", isOn: $controller.captureAreaMode)
                        .toggleStyle(.button)
                        .controlSize(.mini)
                        .font(.caption2.weight(.semibold))
                        .tint(.purple)

                    Spacer()
                }

                Button {
                    _ = session.startDetecting()
                } label: {
                    Label("Detect Object Box", systemImage: "viewfinder")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }

        case .detecting:
            HStack(spacing: 10) {
                Button {
                    session.resetDetection()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .frame(height: 46)
                        .padding(.horizontal, 12)
                }
                .buttonStyle(.bordered)

                Button {
                    session.startCapturing()
                } label: {
                    Label("Start 360° Capture", systemImage: "camera.aperture")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }

        case .capturing:
            VStack(spacing: 9) {
                HStack(spacing: 8) {
                    Text("\(session.numberOfShotsTaken) shots")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)

                    if session.userCompletedScanPass {
                        Label("Pass Complete", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        Text("· Orbit slowly")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        controller.showPointCloudOverlay.toggle()
                    } label: {
                        Label(
                            controller.showPointCloudOverlay ? "Camera" : "3D Dots",
                            systemImage: controller.showPointCloudOverlay ? "camera.fill" : "aqi.medium"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(controller.showPointCloudOverlay ? .cyan : .gray)
                }

                // Multi-pass & flip controls once a 360° pass finishes (critical for thin walls & rims)
                if session.userCompletedScanPass {
                    HStack(spacing: 8) {
                        Button {
                            controller.showPointCloudOverlay = false
                            session.beginNewScanPass()
                        } label: {
                            Label("High Angle", systemImage: "arrow.up.and.down.circle")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            controller.showPointCloudOverlay = false
                            session.beginNewScanPassAfterFlip()
                        } label: {
                            Label("Flip Object", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        controller.startNewSession()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .frame(width: 44, height: 44)
                    }
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())

                    // Manual detail shutter button for tight rims, thin edges, and inner corners
                    Button {
                        if session.canRequestImageCapture {
                            session.requestImageCapture()
                        }
                    } label: {
                        Label("Snap Edge", systemImage: "camera.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(height: 46)
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .disabled(!session.canRequestImageCapture || controller.showPointCloudOverlay)

                    Button {
                        controller.showPointCloudOverlay = false
                        session.finish()
                    } label: {
                        Label("Build 3D", systemImage: "cube.fill")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(session.userCompletedScanPass ? .green : .blue)
                    .disabled(session.numberOfShotsTaken < 8)
                }
            }

        case .finishing:
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Preparing frames for high-detail build...")
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)

        default:
            Button("Start New Scan") {
                controller.startNewSession()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var reconstructingView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 52))
                .foregroundStyle(.blue)

            Text("Building High-Detail 3D Model")
                .font(.title3.weight(.bold))

            Text("Applying object masking and \(controller.highFeatureSensitivity ? "high-sensitivity" : "standard") feature matching to preserve thin walls and small edges.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            VStack(spacing: 8) {
                ProgressView(value: controller.reconstructionProgress)
                    .tint(.blue)
                Text("\(Int(controller.reconstructionProgress * 100))%")
                    .font(.headline.monospacedDigit())
            }
            .padding(.horizontal, 36)

            Button("Cancel") {
                controller.startNewSession()
            }
            .buttonStyle(.bordered)
            .padding(.top, 8)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.05, green: 0.06, blue: 0.09).ignoresSafeArea())
    }

    private func completedPreviewView(url: URL) -> some View {
        ZStack(alignment: .bottom) {
            USDZPreviewContainer(url: url)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Isolated 3D Model Ready")
                            .font(.subheadline.weight(.semibold))
                        Text("\(controller.modelStats.formattedDimensionsMM) · \(controller.modelTriangleCount.formatted()) tris")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.cyan)
                        Text("Drag to orbit · Pinch to zoom · Refine & export below")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        controller.startNewSession()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showPCKitSheet = true
                    } label: {
                        Label("PC Kit", systemImage: "desktopcomputer")
                            .font(.subheadline.weight(.semibold))
                            .frame(height: 46)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .tint(.purple)

                    Button {
                        onOpenExport()
                    } label: {
                        Label("Refine & Export", systemImage: "square.and.arrow.up")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }
            }
            .padding(14)
            .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.94))
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }

    private var unsupportedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 44))
                .foregroundStyle(.blue)
            Text("Object Capture Unavailable")
                .font(.headline)
            Text("Small-object 3D capture requires an iPhone 12 Pro or newer with LiDAR running iOS 17+.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    private func instructionText(for session: ObjectCaptureSession) -> String {
        switch session.state {
        case .ready:
            return "Center your object on a well-lit surface (add tiny matte tape marks on glossy/plain sides for sharp corners), then tap Detect Object Box."
        case .detecting:
            return "Drag box corners tightly around your object — everything outside the box is cropped out automatically."
        case .capturing:
            if controller.showPointCloudOverlay {
                return "Inspect the 3D point cloud for thin-wall gaps. Tap Camera to keep scanning missing spots."
            }
            return session.userCompletedScanPass
                ? "Pass complete! Add a High Angle or Flip Object pass to sharpen thin walls & undersides, or tap Build 3D."
                : "Walk slowly 360° around the object. Tap Snap Edge to capture extra detail on thin rims & corners."
        case .finishing:
            return "Saving captured frames..."
        default:
            return "Ready to scan small objects with bounding-box isolation."
        }
    }

    private func feedbackBanner(for feedback: Set<ObjectCaptureSession.Feedback>) -> String? {
        if feedback.contains(.movingTooFast) { return "Move slower for sharper thin edges" }
        if feedback.contains(.environmentTooDark) { return "Too dark — turn on more light" }
        if feedback.contains(.environmentLowLight) { return "Low light — brighter lighting improves fine detail" }
        if feedback.contains(.objectTooClose) { return "Step back slightly from the object" }
        if feedback.contains(.objectTooFar) { return "Move closer for finer small-object detail" }
        if feedback.contains(.outOfFieldOfView) { return "Keep the object centered in frame" }
        return nil
    }
}

struct USDZPreviewContainer: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        if let scene = try? SCNScene(url: url, options: nil) {
            view.scene = scene
        }
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {}
}
