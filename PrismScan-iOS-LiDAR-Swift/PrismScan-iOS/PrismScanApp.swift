import SwiftUI

enum ScanMode: String, CaseIterable, Identifiable {
    case turntable = "Turntable"
    case walkAround = "Walk-Around"
    case roomLidar = "Room LiDAR"
    var id: String { rawValue }
}

@main
struct PrismScanApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @State private var scanMode: ScanMode = .turntable
    @StateObject private var turntableScanner = TurntableCaptureController()
    @StateObject private var objectScanner = ObjectCaptureController()
    @StateObject private var lidarScanner = LidarScanController()
    @State private var showExportSheet = false
    @State private var showUsageGuide = false

    var body: some View {
        ZStack(alignment: .top) {
            // Active Camera / 3D Scanner Viewport
            Group {
                switch scanMode {
                case .turntable:
                    TurntableScannerView(
                        controller: turntableScanner,
                        onOpenExport: { showExportSheet = true }
                    )
                case .walkAround:
                    ObjectCaptureScannerView(
                        controller: objectScanner,
                        onOpenExport: { showExportSheet = true }
                    )
                case .roomLidar:
                    RoomLidarScannerView(
                        scanner: lidarScanner,
                        onOpenExport: {
                            lidarScanner.pauseScanning()
                            showExportSheet = true
                        }
                    )
                }
            }

            // Unified Top Mode Switcher Bar
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("PrismScan")
                        .font(.headline)

                    Spacer()

                    Button {
                        showUsageGuide = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.body)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Usage Guide")

                    if scanMode == .roomLidar {
                        Button("Export") {
                            lidarScanner.pauseScanning()
                            showExportSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(lidarScanner.filteredTriangleCount == 0)
                    } else if scanMode == .turntable && turntableScanner.completedModelURL != nil {
                        Button("Export") {
                            showExportSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else if scanMode == .walkAround && objectScanner.completedModelURL != nil {
                        Button("Export") {
                            showExportSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                Picker("Scan Mode", selection: $scanMode) {
                    ForEach(ScanMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.76))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .onChange(of: scanMode) { _, nextMode in
            switch nextMode {
            case .turntable:
                objectScanner.cancelAll()
                lidarScanner.pauseScanning()
                if !turntableScanner.isReconstructing && turntableScanner.completedModelURL == nil {
                    turntableScanner.prepareAndStartCamera()
                }
            case .walkAround:
                turntableScanner.stopCameraAndTimers()
                lidarScanner.pauseScanning()
                if objectScanner.session == nil && !objectScanner.isReconstructing && objectScanner.completedModelURL == nil {
                    objectScanner.startNewSession()
                }
            case .roomLidar:
                turntableScanner.stopCameraAndTimers()
                objectScanner.cancelAll()
                lidarScanner.startScanning()
            }
        }
        .sheet(isPresented: $showUsageGuide) {
            UsageGuideSheet()
        }
        .sheet(isPresented: $showExportSheet) {
            if scanMode == .turntable, let url = turntableScanner.completedModelURL {
                ExportShareView(
                    source: .objectCapture(
                        url: url,
                        stats: turntableScanner.modelStats,
                        modeLabel: "Turntable (Spin + Auto-Mask)"
                    )
                )
            } else if scanMode == .walkAround, let url = objectScanner.completedModelURL {
                ExportShareView(
                    source: .objectCapture(
                        url: url,
                        stats: objectScanner.modelStats,
                        modeLabel: "Walk-Around Object Capture"
                    )
                )
            } else {
                ExportShareView(source: .roomLidar(controller: lidarScanner))
            }
        }
    }
}

struct RoomLidarScannerView: View {
    @ObservedObject var scanner: LidarScanController
    var onOpenExport: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            if LidarScanController.isLidarSupported {
                LidarARViewContainer(controller: scanner)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 44))
                        .foregroundStyle(.blue)
                    Text("LiDAR Sensor Required")
                        .font(.headline)
                    Text("Run this app on an iPhone 12 Pro or newer Pro model with LiDAR.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
            }

            // Bottom Spatial-Aware LiDAR Controls
            VStack(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scanner.focusCenter == nil
                             ? "Tap any object in view to isolate it"
                             : "Focus Zone: \(Int(scanner.focusRadiusMeters * 100)) cm radius")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(scanner.focusCenter == nil ? .white : .cyan)
                        Text("\(scanner.filteredTriangleCount.formatted()) kept · \(scanner.triangleCount.formatted()) total tris")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if scanner.focusCenter != nil {
                        Button("Clear Focus") {
                            scanner.clearFocusTarget()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if scanner.focusCenter != nil {
                    HStack(spacing: 10) {
                        Text("Crop")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $scanner.focusRadiusMeters, in: 0.20...2.50, step: 0.05)
                            .tint(.cyan)
                        Text("\(Int(scanner.focusRadiusMeters * 100))cm")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                HStack(spacing: 8) {
                    Toggle("Hide Floor/Walls", isOn: $scanner.excludeRoomSurfaces)
                        .toggleStyle(.button)
                        .controlSize(.mini)
                        .font(.caption2.weight(.semibold))

                    Toggle("Hide Tables/Seats", isOn: $scanner.excludeFurnitureSurfaces)
                        .toggleStyle(.button)
                        .controlSize(.mini)
                        .font(.caption2.weight(.semibold))

                    Spacer()
                }

                HStack(spacing: 12) {
                    Button {
                        scanner.resetScan()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .frame(width: 44, height: 44)
                    }
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())

                    Button {
                        scanner.toggleScanning()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: scanner.isScanning ? "pause.fill" : "dot.radiowaves.left.and.right")
                            Text(scanner.isScanning ? "Pause LiDAR" : "Start LiDAR Scan")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(scanner.isScanning ? .orange : .blue)

                    Button {
                        scanner.showMeshOverlay.toggle()
                    } label: {
                        Image(systemName: scanner.showMeshOverlay ? "eye.fill" : "eye.slash")
                            .frame(width: 44, height: 44)
                    }
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
                }
            }
            .padding(14)
            .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }
}

struct UsageGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("1. Turntable Mode (Spin the Item)") {
                    Label("Best for small/medium items you can spin in place against a plain backdrop.", systemImage: "arrow.triangle.2.circlepath.camera")
                    Label("Tap the item, lower the EV slider slightly if highlights clip, then tap the Lock icon to freeze focus and lighting.", systemImage: "lock.fill")
                    Label("Keep Auto-Mask ON (check the bottom-left cutout thumbnail). Tap Auto-Spin or snap manually every ~10° for 36–60 shots across 2–3 heights.", systemImage: "camera.aperture")
                    Label("Tap Build 3D to reconstruct on-device, OR tap PC Kit to send a masked ZIP to your Windows RTX PC for ultra-detailed meshes.", systemImage: "desktopcomputer")
                }

                Section("2. Walk-Around Mode (Move Around Item)") {
                    Label("Best when you have space to walk 360° around a stationary item.", systemImage: "figure.walk")
                    Label("Tap Detect Object Box and drag the 3D box corners tightly around ONLY your item to exclude the table and walls.", systemImage: "viewfinder")
                    Label("Tap Snap Edge for extra close-up detail on thin rims, check 3D Dots mid-scan for gaps, and use High Angle or Flip Object before Build 3D.", systemImage: "cube.fill")
                }

                Section("3. Room LiDAR Mode (Large Objects & Spaces)") {
                    Label("Fast live LiDAR meshing for large furniture or rooms.", systemImage: "dot.radiowaves.left.and.right")
                    Label("Tap an object in view to drop a cyan Focus Zone sphere, dial in the Crop slider, and toggle Hide Floor/Walls or Hide Tables/Seats.", systemImage: "scope")
                }

                Section("4. Quick Tips for Sharp Results") {
                    Label("Use bright, soft, shadow-free lighting—avoid harsh overhead glare.", systemImage: "sun.max.fill")
                    Label("Glossy, transparent, or solid featureless items scan much cleaner with matte spray, light dry-shampoo dusting, or tiny painter's tape dots.", systemImage: "sparkles")
                    Label("In Refine & Export, keep Remove Floating Noise ON and Thin-Wall Smooth at 1–2 passes for clean 3D-printer STL files.", systemImage: "slider.horizontal.3")
                }
            }
            .navigationTitle("How to Use PrismScan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
