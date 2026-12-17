import Foundation
import SwiftUI
import AVFoundation
import Vision
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import RealityKit
import SceneKit

struct ShotQualityMetrics: Sendable {
    let isBlurry: Bool
    let hasGlare: Bool
    let subjectFillRatio: Double
    let warningText: String?

    var isOptimal: Bool { warningText == nil }

    static let neutral = ShotQualityMetrics(
        isBlurry: false,
        hasGlare: false,
        subjectFillRatio: 0.35,
        warningText: nil
    )
}

@MainActor
final class TurntableCaptureController: NSObject, ObservableObject {
    @Published var isCameraRunning = false
    @Published var isAutoCapturing = false
    @Published var autoIntervalSeconds: Double = 1.5
    @Published var shotCount: Int = 0
    @Published var maskedShotCount: Int = 0
    @Published var isBusyCapturing = false
    @Published var isFocusExposureLocked = false
    @Published var autoMaskBackground = true
    @Published var hasDepthDelivery = false

    // Lighting & glare control
    @Published var isFillTorchOn = false
    @Published var exposureBiasEV: Float = 0.0
    @Published var lastQuality: ShotQualityMetrics?

    @Published var lastPreviewImage: UIImage?
    @Published var statusBadge: String?
    @Published var errorMessage: String?

    @Published var isReconstructing = false
    @Published var reconstructionProgress: Double = 0.0
    @Published var completedModelURL: URL?
    @Published var modelStats: MeshInspectionStats = .empty

    let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.prismscan.turntable.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var activeDevice: AVCaptureDevice?
    private var isConfigured = false

    private var scanRootURL: URL?
    private(set) var imagesDirURL: URL?
    private var outputModelURL: URL?
    private var savedShotPairs: [(imageURL: URL, maskURL: URL?)] = []

    private var autoTimerTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?
    private var photogrammetrySession: PhotogrammetrySession?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static var isPhotogrammetrySupported: Bool {
        PhotogrammetrySession.isSupported
    }

    func prepareAndStartCamera() {
        errorMessage = nil
        if imagesDirURL == nil {
            createFreshScanFolder()
        }

        if isConfigured {
            startCameraSession()
            return
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authStatus == .denied || authStatus == .restricted {
            errorMessage = "Camera access denied. Enable Camera access for PrismScan in iPhone Settings."
            return
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .photo

            let device =
                AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) ??
                AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) ??
                AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

            guard let camera = device,
                  let input = try? AVCaptureDeviceInput(device: camera),
                  self.captureSession.canAddInput(input) else {
                self.captureSession.commitConfiguration()
                Task { @MainActor in
                    self.errorMessage = "Could not open rear camera."
                }
                return
            }

            self.captureSession.addInput(input)

            guard self.captureSession.canAddOutput(self.photoOutput) else {
                self.captureSession.commitConfiguration()
                Task { @MainActor in
                    self.errorMessage = "Could not attach photo capture output."
                }
                return
            }
            self.captureSession.addOutput(self.photoOutput)

            var depthReady = false
            if self.photoOutput.isDepthDataDeliverySupported {
                self.photoOutput.isDepthDataDeliveryEnabled = true
                depthReady = true
            }

            self.captureSession.commitConfiguration()
            self.captureSession.startRunning()

            Task { @MainActor in
                self.activeDevice = camera
                self.isConfigured = true
                self.hasDepthDelivery = depthReady
                self.isCameraRunning = true
            }
        }
    }

    func startCameraSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
            Task { @MainActor in
                self.isCameraRunning = true
            }
        }
    }

    func stopCameraAndTimers() {
        stopAutoCapture()
        setFillTorch(enabled: false)
        reconstructionTask?.cancel()
        reconstructionTask = nil
        photogrammetrySession?.cancel()
        photogrammetrySession = nil
        isReconstructing = false

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            Task { @MainActor in
                self.isCameraRunning = false
            }
        }
    }

    func resetScan() {
        stopAutoCapture()
        reconstructionTask?.cancel()
        reconstructionTask = nil
        photogrammetrySession?.cancel()
        photogrammetrySession = nil

        isReconstructing = false
        reconstructionProgress = 0.0
        completedModelURL = nil
        modelStats = .empty
        shotCount = 0
        maskedShotCount = 0
        lastPreviewImage = nil
        lastQuality = nil
        statusBadge = nil
        errorMessage = nil
        savedShotPairs.removeAll()

        createFreshScanFolder()
        prepareAndStartCamera()
    }

    func undoLastShot() {
        guard let last = savedShotPairs.popLast() else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: last.imageURL)
        if let maskURL = last.maskURL {
            try? fm.removeItem(at: maskURL)
            maskedShotCount = max(0, maskedShotCount - 1)
        }
        shotCount = savedShotPairs.count
        statusBadge = "Removed last shot"
    }

    func toggleAutoCapture() {
        if isAutoCapturing {
            stopAutoCapture()
        } else {
            startAutoCapture()
        }
    }

    func startAutoCapture() {
        guard !isAutoCapturing, !isReconstructing else { return }
        isAutoCapturing = true
        statusBadge = "Auto-spin active — turn item slowly"

        autoTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isAutoCapturing else { break }
                if !self.isBusyCapturing {
                    self.captureSinglePhoto()
                }
                let nanos = UInt64(max(0.8, self.autoIntervalSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    func stopAutoCapture() {
        isAutoCapturing = false
        autoTimerTask?.cancel()
        autoTimerTask = nil
    }

    func toggleFillTorch() {
        setFillTorch(enabled: !isFillTorchOn)
    }

    private func setFillTorch(enabled: Bool) {
        guard let device = activeDevice, device.hasTorch else {
            isFillTorchOn = false
            return
        }
        do {
            try device.lockForConfiguration()
            if enabled {
                try device.setTorchModeOn(level: 0.25)
                isFillTorchOn = true
                statusBadge = "Soft fill light ON (25%)"
            } else {
                device.torchMode = .off
                isFillTorchOn = false
            }
            device.unlockForConfiguration()
        } catch {
            isFillTorchOn = false
        }
    }

    func applyExposureBias(_ ev: Float) {
        exposureBiasEV = ev
        guard let device = activeDevice else { return }
        let clamped = min(max(ev, device.minExposureTargetBias), device.maxExposureTargetBias)
        do {
            try device.lockForConfiguration()
            device.setExposureTargetBias(clamped, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            // Ignore transient lock failure
        }
    }

    func toggleFocusExposureLock() {
        guard let device = activeDevice else { return }
        do {
            try device.lockForConfiguration()
            if isFocusExposureLocked {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                isFocusExposureLocked = false
                statusBadge = "Auto focus & exposure restored"
            } else {
                if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
                isFocusExposureLocked = true
                statusBadge = "AF/AE locked for consistent lighting"
            }
            device.unlockForConfiguration()
        } catch {
            errorMessage = "Could not toggle AE/AF lock."
        }
    }

    func focusAtNormalizedPoint(_ point: CGPoint) {
        guard let device = activeDevice else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
            }
            device.unlockForConfiguration()
            statusBadge = "Focused on subject"
        } catch {
            // Ignore transient lock failure
        }
    }

    func captureSinglePhoto() {
        guard isCameraRunning, !isBusyCapturing else { return }
        isBusyCapturing = true
        errorMessage = nil

        let settings: AVCapturePhotoSettings
        if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }

        if photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
        }
        settings.flashMode = .off

        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func startReconstruction() {
        guard PhotogrammetrySession.isSupported else {
            errorMessage = "On-device 3D building requires an iPhone 12 Pro or newer with LiDAR and iOS 17+."
            return
        }
        guard shotCount >= 12, let imagesDir = imagesDirURL, let outputURL = outputModelURL else {
            errorMessage = "Capture at least 12 sharp photos around the item first (35–60 recommended)."
            return
        }

        stopAutoCapture()
        setFillTorch(enabled: false)

        // Pause camera hardware so GPU/Neural Engine have full memory for 3D reconstruction
        sessionQueue.async { [weak self] in
            self?.captureSession.stopRunning()
            Task { @MainActor in
                self?.isCameraRunning = false
            }
        }

        isReconstructing = true
        reconstructionProgress = 0.0
        errorMessage = nil

        let useObjectMasking = autoMaskBackground

        reconstructionTask = Task { [weak self] in
            guard let self else { return }
            do {
                var photoConfig = PhotogrammetrySession.Configuration()
                photoConfig.checkpointDirectory = nil
                photoConfig.isObjectMaskingEnabled = useObjectMasking
                photoConfig.featureSensitivity = .high
                photoConfig.sampleOrdering = .unordered

                let session = try PhotogrammetrySession(
                    input: imagesDir,
                    configuration: photoConfig
                )
                self.photogrammetrySession = session

                let request = PhotogrammetrySession.Request.modelFile(
                    url: outputURL,
                    detail: .reduced
                )
                try session.process(requests: [request])

                for try await output in session.outputs {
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
                        self.errorMessage = "On-device build failed: \(error.localizedDescription). Try Export PC Kit (.zip) for your RTX GPU!"
                        self.isReconstructing = false
                        self.startCameraSession()
                    case .processingCancelled:
                        self.isReconstructing = false
                    case .processingComplete:
                        if self.completedModelURL == nil && self.isReconstructing {
                            self.isReconstructing = false
                            self.startCameraSession()
                        }
                    default:
                        break
                    }
                }
            } catch {
                self.errorMessage = "Reconstruction error: \(error.localizedDescription)"
                self.isReconstructing = false
                self.startCameraSession()
            }
        }
    }

    private func createFreshScanFolder() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PrismScan_Turntable_\(UUID().uuidString)", isDirectory: true)
        let images = root.appendingPathComponent("Images", isDirectory: true)
        let output = root.appendingPathComponent("PrismScan_Turntable.usdz")
        try? fm.createDirectory(at: images, withIntermediateDirectories: true)
        self.scanRootURL = root
        self.imagesDirURL = images
        self.outputModelURL = output
    }

    private func processCapturedPhotoData(_ data: Data, shouldMask: Bool) {
        guard let imagesDir = imagesDirURL else {
            isBusyCapturing = false
            return
        }

        let shotNumber = savedShotPairs.count + 1
        let stem = String(format: "shot_%04d", shotNumber)
        let isHEVC = photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let imageURL = imagesDir.appendingPathComponent(stem).appendingPathExtension(isHEVC ? "heic" : "jpg")
        let maskURL = imagesDir.appendingPathComponent("\(stem)_mask").appendingPathExtension("png")
        let context = self.ciContext

        Task.detached(priority: .userInitiated) {
            do {
                try data.write(to: imageURL, options: .atomic)

                var finalMaskURL: URL? = nil
                var previewUIImage: UIImage? = nil
                var quality: ShotQualityMetrics = .neutral

                if shouldMask {
                    let maskOutcome = Self.generateAlignedForegroundMaskAndQuality(
                        from: data,
                        destinationMaskURL: maskURL,
                        ciContext: context
                    )
                    finalMaskURL = maskOutcome.savedMask ? maskURL : nil
                    previewUIImage = maskOutcome.previewThumbnail
                    quality = maskOutcome.quality
                } else if let ui = UIImage(data: data) {
                    previewUIImage = ui
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.savedShotPairs.append((imageURL: imageURL, maskURL: finalMaskURL))
                    self.shotCount = self.savedShotPairs.count
                    if finalMaskURL != nil {
                        self.maskedShotCount += 1
                    }
                    if let previewUIImage {
                        self.lastPreviewImage = previewUIImage
                    }
                    self.lastQuality = quality

                    if let warning = quality.warningText {
                        self.statusBadge = warning
                    } else if shouldMask && finalMaskURL == nil {
                        self.statusBadge = "Shot \(self.shotCount) saved (low subject contrast)"
                    } else {
                        self.statusBadge = "Shot \(self.shotCount) · Sharp & Clean Light"
                    }
                    self.isBusyCapturing = false
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage = "Could not save shot: \(error.localizedDescription)"
                    self?.isBusyCapturing = false
                }
            }
        }
    }

    /// Runs Apple's iOS 17+ Neural Engine foreground instance mask, saves an 8-bit grayscale
    /// `{stem}_mask.png` aligned to the exact HEIC pixel buffer & EXIF orientation, and evaluates
    /// sharpness (blur), specular glare, and framing coverage on the subject pixels.
    private nonisolated static func generateAlignedForegroundMaskAndQuality(
        from imageData: Data,
        destinationMaskURL: URL,
        ciContext: CIContext
    ) -> (savedMask: Bool, previewThumbnail: UIImage?, quality: ShotQualityMetrics) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let rawCGImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (false, UIImage(data: imageData), .neutral)
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let exifRaw = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let exifOrientation = CGImagePropertyOrientation(rawValue: exifRaw) ?? .up

        let handler = VNImageRequestHandler(
            cgImage: rawCGImage,
            orientation: exifOrientation,
            options: [:]
        )
        let request = VNGenerateForegroundInstanceMaskRequest()

        do {
            try handler.perform([request])
            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else {
                return (false, UIImage(data: imageData), ShotQualityMetrics(
                    isBlurry: false,
                    hasGlare: false,
                    subjectFillRatio: 0,
                    warningText: "No clear object detected — use a plainer backdrop"
                ))
            }

            let maskBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )

            let rawWidth = rawCGImage.width
            let rawHeight = rawCGImage.height
            let maskCI = CIImage(cvPixelBuffer: maskBuffer)

            let scaleX = CGFloat(rawWidth) / max(1, maskCI.extent.width)
            let scaleY = CGFloat(rawHeight) / max(1, maskCI.extent.height)
            let alignedMaskCI = maskCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            let targetRect = CGRect(x: 0, y: 0, width: rawWidth, height: rawHeight)

            // Write 8-bit grayscale PNG matching raw pixel buffer + EXIF orientation
            guard let grayMaskCG = ciContext.createCGImage(
                alignedMaskCI,
                from: targetRect,
                format: .L8,
                colorSpace: CGColorSpaceCreateDeviceGray()
            ),
            let destination = CGImageDestinationCreateWithURL(
                destinationMaskURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                return (false, UIImage(data: imageData), .neutral)
            }

            let meta: [CFString: Any] = [kCGImagePropertyOrientation: exifRaw]
            CGImageDestinationAddImage(destination, grayMaskCG, meta as CFDictionary)
            let ok = CGImageDestinationFinalize(destination)

            let rawCI = CIImage(cgImage: rawCGImage)

            // Evaluate blur, specular glare, and framing coverage on a compact 160px sample
            let quality = evaluateSubjectQuality(
                rawCI: rawCI,
                maskCI: alignedMaskCI,
                extent: targetRect,
                ciContext: ciContext
            )

            // Build small upright cutout thumbnail so user visually verifies background removal
            let blend = CIFilter.blendWithMask()
            blend.inputImage = rawCI
            blend.maskImage = alignedMaskCI
            blend.backgroundImage = CIImage(color: CIColor(red: 0.06, green: 0.07, blue: 0.11, alpha: 1.0))
                .cropped(to: targetRect)

            var preview: UIImage? = nil
            if let blended = blend.outputImage {
                let upright = blended.oriented(exifOrientation)
                let thumbScale = min(1.0, 220.0 / max(upright.extent.width, upright.extent.height))
                let small = upright.transformed(by: CGAffineTransform(scaleX: thumbScale, y: thumbScale))
                if let thumbCG = ciContext.createCGImage(small, from: small.extent) {
                    preview = UIImage(cgImage: thumbCG)
                }
            }

            return (ok, preview ?? UIImage(data: imageData), quality)
        } catch {
            return (false, UIImage(data: imageData), .neutral)
        }
    }

    private nonisolated static func evaluateSubjectQuality(
        rawCI: CIImage,
        maskCI: CIImage,
        extent: CGRect,
        ciContext: CIContext
    ) -> ShotQualityMetrics {
        let sampleW = 160
        let sampleH = max(90, Int(Double(sampleW) * Double(extent.height / max(1, extent.width))))
        let sx = CGFloat(sampleW) / max(1, extent.width)
        let sy = CGFloat(sampleH) / max(1, extent.height)
        let sampleRect = CGRect(x: 0, y: 0, width: sampleW, height: sampleH)

        let smallRGB = rawCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let smallMask = maskCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        var rgbaBytes = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        var maskBytes = [UInt8](repeating: 0, count: sampleW * sampleH)

        ciContext.render(
            smallRGB,
            toBitmap: &rgbaBytes,
            rowBytes: sampleW * 4,
            bounds: sampleRect,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        ciContext.render(
            smallMask,
            toBitmap: &maskBytes,
            rowBytes: sampleW,
            bounds: sampleRect,
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )

        var subjectPixels = 0
        var glarePixels = 0
        var gradSum: Double = 0
        var gradCount = 0

        for y in 1..<(sampleH - 1) {
            for x in 1..<(sampleW - 1) {
                let idx = y * sampleW + x
                guard maskBytes[idx] > 128 else { continue }
                subjectPixels += 1

                let p = idx * 4
                let r = Int(rgbaBytes[p])
                let g = Int(rgbaBytes[p + 1])
                let b = Int(rgbaBytes[p + 2])
                if r > 246 && g > 246 && b > 246 {
                    glarePixels += 1
                }

                // Simple luminance gradient magnitude inside subject for blur/texture sharpness
                let luma = (r * 3 + g * 6 + b) / 10
                let pR = (idx + 1) * 4
                let lumaR = (Int(rgbaBytes[pR]) * 3 + Int(rgbaBytes[pR + 1]) * 6 + Int(rgbaBytes[pR + 2])) / 10
                let pD = (idx + sampleW) * 4
                let lumaD = (Int(rgbaBytes[pD]) * 3 + Int(rgbaBytes[pD + 1]) * 6 + Int(rgbaBytes[pD + 2])) / 10

                let gx = Double(lumaR - luma)
                let gy = Double(lumaD - luma)
                gradSum += sqrt(gx * gx + gy * gy)
                gradCount += 1
            }
        }

        let totalPixels = max(1, (sampleW - 2) * (sampleH - 2))
        let fillRatio = Double(subjectPixels) / Double(totalPixels)
        let glareRatio = subjectPixels > 0 ? Double(glarePixels) / Double(subjectPixels) : 0
        let avgGrad = gradCount > 0 ? gradSum / Double(gradCount) : 0

        let hasGlare = glareRatio > 0.14
        let isBlurry = subjectPixels > 80 && avgGrad < 4.5

        var warning: String? = nil
        if fillRatio < 0.08 {
            warning = "Move closer — object fills only \(Int(fillRatio * 100))% of frame"
        } else if fillRatio > 0.84 {
            warning = "Step back slightly so edges don't clip"
        } else if hasGlare {
            warning = "Glare detected — lower EV slider, soften light, or add matte prep"
        } else if isBlurry {
            warning = "Low sharpness — pause spinning before snapping or add matte texture"
        }

        return ShotQualityMetrics(
            isBlurry: isBlurry,
            hasGlare: hasGlare,
            subjectFillRatio: fillRatio,
            warningText: warning
        )
    }
}

extension TurntableCaptureController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            Task { @MainActor [weak self] in
                self?.errorMessage = "Photo capture error: \(error.localizedDescription)"
                self?.isBusyCapturing = false
            }
            return
        }

        guard let data = photo.fileDataRepresentation() else {
            Task { @MainActor [weak self] in
                self?.isBusyCapturing = false
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.processCapturedPhotoData(data, shouldMask: self.autoMaskBackground)
        }
    }
}

// MARK: - Turntable SwiftUI View & Live Camera Preview

struct TurntableScannerView: View {
    @ObservedObject var controller: TurntableCaptureController
    var onOpenExport: () -> Void

    @State private var showPCKitSheet = false
    @State private var showPrepGuide = false

    var body: some View {
        ZStack(alignment: .bottom) {
            if !TurntableCaptureController.isPhotogrammetrySupported {
                unsupportedView
            } else if controller.isReconstructing {
                reconstructingView
            } else if let modelURL = controller.completedModelURL {
                completedPreviewView(url: modelURL)
            } else {
                liveCameraCaptureView
            }
        }
        .onAppear {
            if !controller.isReconstructing && controller.completedModelURL == nil {
                controller.prepareAndStartCamera()
            }
        }
        .sheet(isPresented: $showPCKitSheet) {
            if let dir = controller.imagesDirURL {
                PCPhotoKitExportSheet(imagesDirectory: dir, photoCount: controller.shotCount)
            }
        }
        .sheet(isPresented: $showPrepGuide) {
            CapturePrepGuideSheet()
        }
    }

    private var liveCameraCaptureView: some View {
        ZStack(alignment: .bottom) {
            TurntableCameraPreview(
                session: controller.captureSession,
                onTapNormalizedPoint: { pt in
                    controller.focusAtNormalizedPoint(pt)
                }
            )
            .ignoresSafeArea()

            // Subtle turntable framing guide in the center of the screen
            GeometryReader { geo in
                let size = min(geo.size.width * 0.72, 290)
                ZStack {
                    RoundedRectangle(cornerRadius: 24)
                        .strokeBorder(
                            controller.isAutoCapturing ? Color.green.opacity(0.65) : Color.cyan.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.5, dash: [8, 6])
                        )
                        .frame(width: size, height: size * 1.12)

                    Ellipse()
                        .stroke(Color.white.opacity(0.28), lineWidth: 1)
                        .frame(width: size * 0.75, height: 34)
                        .offset(y: size * 0.44)
                }
                .position(x: geo.size.width * 0.5, y: geo.size.height * 0.45)
                .allowsHitTesting(false)
            }

            VStack(spacing: 8) {
                if let errorMessage = controller.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.86))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else if let statusBadge = controller.statusBadge {
                    let isWarn = (controller.lastQuality?.isOptimal == false)
                    Text(statusBadge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isWarn ? .black : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(isWarn ? Color.yellow : Color.black.opacity(0.75))
                        .clipShape(Capsule())
                }

                // Bottom Turntable Control Deck
                VStack(spacing: 9) {
                    // Header: Cutout thumbnail + Shot counter + Torch + AE/AF Lock + Prep Tips
                    HStack(spacing: 8) {
                        if let thumb = controller.lastPreviewImage {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(
                                            (controller.lastQuality?.isOptimal == false) ? Color.yellow : Color.cyan.opacity(0.65),
                                            lineWidth: 1.2
                                        )
                                )
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(controller.shotCount) shots\(controller.autoMaskBackground ? " · \(controller.maskedShotCount) masked" : "")")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.white)
                            Text(controller.shotCount < 12
                                 ? "Turn ~10° per shot (36–60 across 2–3 heights)"
                                 : "Build on iPhone OR export PC Kit for RTX GPU")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button {
                            controller.toggleFillTorch()
                        } label: {
                            Image(systemName: controller.isFillTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(controller.isFillTorchOn ? .yellow : .gray)

                        Button {
                            controller.toggleFocusExposureLock()
                        } label: {
                            Image(systemName: controller.isFocusExposureLocked ? "lock.fill" : "lock.open")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(controller.isFocusExposureLocked ? .yellow : .gray)

                        Button {
                            showPrepGuide = true
                        } label: {
                            Image(systemName: "lightbulb.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(.cyan)
                    }

                    // Exposure Bias (Glare Control) + Auto-Mask + Spin Interval row
                    HStack(spacing: 8) {
                        Toggle("Auto-Mask", isOn: $controller.autoMaskBackground)
                            .toggleStyle(.button)
                            .controlSize(.mini)
                            .font(.caption2.weight(.semibold))
                            .tint(.cyan)

                        HStack(spacing: 4) {
                            Text("EV")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { controller.exposureBiasEV },
                                    set: { controller.applyExposureBias($0) }
                                ),
                                in: -1.5...1.0,
                                step: 0.25
                            )
                            .tint(.yellow)
                        }

                        Picker("Interval", selection: $controller.autoIntervalSeconds) {
                            Text("1.0s").tag(1.0)
                            Text("1.5s").tag(1.5)
                            Text("2.5s").tag(2.5)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 124)
                    }

                    // Primary Capture & Export Row
                    HStack(spacing: 8) {
                        Button {
                            if controller.shotCount > 0 {
                                controller.undoLastShot()
                            } else {
                                controller.resetScan()
                            }
                        } label: {
                            Image(systemName: controller.shotCount > 0 ? "arrow.uturn.backward" : "arrow.counterclockwise")
                                .frame(width: 40, height: 40)
                        }
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                        .disabled(controller.shotCount == 0)

                        Button {
                            controller.toggleAutoCapture()
                        } label: {
                            Label(
                                controller.isAutoCapturing ? "Stop" : "Auto-Spin",
                                systemImage: controller.isAutoCapturing ? "stop.fill" : "arrow.triangle.2.circlepath.camera"
                            )
                            .font(.caption.weight(.semibold))
                            .frame(height: 44)
                            .padding(.horizontal, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(controller.isAutoCapturing ? .orange : .cyan)

                        Button {
                            controller.captureSinglePhoto()
                        } label: {
                            Image(systemName: "camera.circle.fill")
                                .font(.title2)
                                .frame(width: 44, height: 44)
                        }
                        .background(Color.white.opacity(0.18))
                        .clipShape(Circle())
                        .disabled(controller.isBusyCapturing || controller.isAutoCapturing)

                        Button {
                            controller.stopAutoCapture()
                            showPCKitSheet = true
                        } label: {
                            Label("PC Kit", systemImage: "desktopcomputer")
                                .font(.caption.weight(.semibold))
                                .frame(height: 44)
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(.purple)
                        .disabled(controller.shotCount < 6)

                        Button {
                            controller.startReconstruction()
                        } label: {
                            Text("Build 3D")
                                .font(.caption.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(controller.shotCount >= 24 ? .green : .blue)
                        .disabled(controller.shotCount < 12)
                    }
                }
                .padding(12)
                .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.93))
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
    }

    private var reconstructingView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 52))
                .foregroundStyle(.cyan)

            Text("Building 3D Model from Turntable")
                .font(.title3.weight(.bold))

            Text("Matching \(controller.shotCount) masked turntable angles with high-sensitivity reconstruction on-device.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            VStack(spacing: 8) {
                ProgressView(value: controller.reconstructionProgress)
                    .tint(.cyan)
                Text("\(Int(controller.reconstructionProgress * 100))%")
                    .font(.headline.monospacedDigit())
            }
            .padding(.horizontal, 36)

            Button("Cancel") {
                controller.resetScan()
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
                        Text("Turntable 3D Model Ready")
                            .font(.subheadline.weight(.semibold))
                        Text("\(controller.modelStats.formattedDimensionsMM) · \(controller.modelStats.triangles.formatted()) tris")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.cyan)
                        Text("Drag to orbit · Export 3D mesh OR send PC Kit to RTX GPU")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        controller.resetScan()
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
                .foregroundStyle(.cyan)
            Text("On-Device 3D Reconstruction Unavailable")
                .font(.headline)
            Text("Turntable 3D building requires an iPhone 12 Pro or newer with LiDAR running iOS 17+.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }
}

struct CapturePrepGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("1. Lighting & Turntable Setup") {
                    Label("Use soft, even light from multiple sides to eliminate dark shadows on the spinning surface.", systemImage: "sun.max.fill")
                    Label("Place a plain solid backdrop (poster board or matte cloth) behind the turntable so Auto-Mask cleanly isolates the item.", systemImage: "rectangle.portrait.fill")
                    Label("Tap the item, lower the EV slider slightly if highlights clip, and tap the Lock icon to keep exposure steady.", systemImage: "lock.fill")
                }

                Section("2. Matte Prep for Shiny or Plain Objects") {
                    Label("Glossy plastic, glass, and shiny metal reflect light differently at each angle and confuse 3D matching.", systemImage: "sparkles")
                    Label("Dust lightly with dry shampoo, evaporating 3D scanning spray (AESUB), or place tiny painter's tape dots on featureless surfaces.", systemImage: "wand.and.stars")
                }

                Section("3. RTX Desktop Power Workflow (500k+ Triangles)") {
                    Label("Shoot 36–60 sharp photos across 2–3 camera heights (eye level + 40° angled down + flipped underside).", systemImage: "camera.aperture")
                    Label("Tap PC Kit (.zip) to export upright JPEGs + RealityCapture (.jpg.mask.png) & Meshroom (masks/) masks.", systemImage: "desktopcomputer")
                    Label("Drop the unzipped photos/ folder straight into RealityCapture or Meshroom on your NVIDIA RTX PC for desktop-grade STL/OBJ meshes.", systemImage: "bolt.fill")
                }
            }
            .navigationTitle("Pro Capture Guide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Got It") { dismiss() }
                }
            }
        }
    }
}

struct TurntableCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onTapNormalizedPoint: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapNormalizedPoint: onTapNormalizedPoint)
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.session = session
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject {
        let onTapNormalizedPoint: (CGPoint) -> Void
        init(onTapNormalizedPoint: @escaping (CGPoint) -> Void) {
            self.onTapNormalizedPoint = onTapNormalizedPoint
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? PreviewUIView else { return }
            let location = gesture.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            onTapNormalizedPoint(devicePoint)
        }
    }
}
