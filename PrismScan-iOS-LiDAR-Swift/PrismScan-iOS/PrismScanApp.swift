import SwiftUI

enum ScanMode: String, CaseIterable, Identifiable {
    case smallObject = "Small Object"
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
    @State private var scanMode: ScanMode = .smallObject
    @StateObject private var objectScanner = ObjectCaptureController()
    @StateObject private var lidarScanner = LidarScanController()
    @State private var showExportSheet = false

    var body: some View {
        ZStack(alignment: .top) {
            // Active Camera / 3D Scanner Viewport
            Group {
                if scanMode == .smallObject {
                    ObjectCaptureScannerView(
                        controller: objectScanner,
                        onOpenExport: { showExportSheet = true }
                    )
                } else {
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
                HStack(spacing: 10) {
                    Text("PrismScan")
                        .font(.headline)

                    Spacer()

                    if scanMode == .roomLidar {
                        Button("Export") {
                            lidarScanner.pauseScanning()
                            showExportSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(lidarScanner.filteredTriangleCount == 0)
                    } else if objectScanner.completedModelURL != nil {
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
            if nextMode == .smallObject {
                lidarScanner.pauseScanning()
                if objectScanner.session == nil && !objectScanner.isReconstructing && objectScanner.completedModelURL == nil {
                    objectScanner.startNewSession()
                }
            } else {
                objectScanner.cancelAll()
                lidarScanner.startScanning()
            }
        }
        .sheet(isPresented: $showExportSheet) {
            if scanMode == .smallObject, let url = objectScanner.completedModelURL {
                ExportShareView(
                    source: .objectCapture(
                        url: url,
                        stats: objectScanner.modelStats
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
