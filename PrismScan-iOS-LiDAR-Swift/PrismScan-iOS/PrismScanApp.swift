import SwiftUI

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
    @StateObject private var scanner = LidarScanController()
    @State private var showExportSheet = false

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
                    Text("Run this app on an iPhone 12 Pro or newer Pro model (or iPad Pro with LiDAR).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }

            // Top HUD bar
            VStack {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PrismScan LiDAR")
                            .font(.headline)
                        Text("\(scanner.triangleCount.formatted()) tris · \(scanner.anchorCount) mesh chunks")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Export & Share") {
                        scanner.pauseScanning()
                        showExportSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(scanner.triangleCount == 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 12)
                .padding(.top, 8)

                Spacer()
            }

            // Bottom LiDAR Capture Controls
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
                    .frame(height: 48)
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
            .padding(14)
            .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 14)
            .padding(.bottom, 16)
        }
        .sheet(isPresented: $showExportSheet) {
            ExportShareView(controller: scanner)
        }
    }
}
