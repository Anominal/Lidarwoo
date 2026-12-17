import SwiftUI

enum ScanExportSource {
    case objectCapture(url: URL, stats: MeshInspectionStats, modeLabel: String = "Small Object (Isolated)")
    case roomLidar(controller: LidarScanController)
}

struct ExportShareView: View {
    let source: ScanExportSource
    @Environment(\.dismiss) private var dismiss

    @State private var useCase: ScanUseCase = .printing
    @State private var options = MeshExportOptions()
    @State private var exportedURL: URL?
    @State private var isExporting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Target Workflow") {
                    Picker("Use Case", selection: $useCase) {
                        ForEach(ScanUseCase.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: useCase) { _, next in
                        options.format = next.defaultFormat
                        options.unit = next.defaultUnit
                        options.zUp = next.defaultZUp
                        exportedURL = nil
                    }
                }

                Section("Format & Scale") {
                    TextField("File name", text: $options.filename)
                        .onChange(of: options.filename) { _, _ in exportedURL = nil }

                    Picker("File Format", selection: $options.format) {
                        ForEach(ModelExportFormat.allCases) { fmt in
                            Text(fmt.rawValue).tag(fmt)
                        }
                    }
                    .onChange(of: options.format) { _, _ in exportedURL = nil }

                    Picker("Units", selection: $options.unit) {
                        ForEach(ExportUnit.allCases) { unit in
                            Text(unit.rawValue).tag(unit)
                        }
                    }
                    .onChange(of: options.unit) { _, _ in exportedURL = nil }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Scale")
                            Spacer()
                            Text("\(Int(options.scaleMultiplier * 100))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $options.scaleMultiplier, in: 0.25...2.5, step: 0.05)
                            .onChange(of: options.scaleMultiplier) { _, _ in exportedURL = nil }
                    }

                    Toggle("Z-Up (3D Slicers / CAD)", isOn: $options.zUp)
                        .onChange(of: options.zUp) { _, _ in exportedURL = nil }

                    Toggle("Center & Ground Floor", isOn: $options.centerAndGround)
                        .onChange(of: options.centerAndGround) { _, _ in exportedURL = nil }
                }

                Section {
                    Toggle("Remove Floating Noise", isOn: $options.removeFloatingIslands)
                        .onChange(of: options.removeFloatingIslands) { _, _ in exportedURL = nil }

                    Stepper(
                        "Thin-Wall Smooth: \(options.taubinSmoothPasses) \(options.taubinSmoothPasses == 1 ? "pass" : "passes")",
                        value: $options.taubinSmoothPasses,
                        in: 0...5
                    )
                    .onChange(of: options.taubinSmoothPasses) { _, _ in exportedURL = nil }

                    if options.taubinSmoothPasses > 0 {
                        Toggle("Protect Sharp Edges & Rims", isOn: $options.preserveSharpEdges)
                            .onChange(of: options.preserveSharpEdges) { _, _ in exportedURL = nil }
                    }

                    if options.format == .usdz {
                        Toggle("Keep Original Photo Textures", isOn: $options.keepOriginalUSDZTextures)
                            .onChange(of: options.keepOriginalUSDZTextures) { _, _ in exportedURL = nil }
                    }
                } header: {
                    Text("Small Geometry & Thin-Wall Refinement")
                } footer: {
                    Text("Uses volume-preserving Taubin smoothing so surface ripple is reduced without shrinking thin walls or rounding crisp rims.")
                }

                Section("Scan Measurements") {
                    switch source {
                    case .objectCapture(_, let stats, let modeLabel):
                        LabeledContent("Mode", value: modeLabel)
                        LabeledContent("Size (W × D × H)", value: stats.formattedDimensionsMM)
                        LabeledContent("Triangles", value: stats.triangles.formatted())
                        LabeledContent("Vertices", value: stats.vertices.formatted())
                    case .roomLidar(let controller):
                        LabeledContent("Mode", value: "Room / Surface LiDAR")
                        LabeledContent("Kept Triangles", value: controller.filteredTriangleCount.formatted())
                        LabeledContent("Total Captured", value: controller.triangleCount.formatted())
                        if controller.focusCenter != nil {
                            LabeledContent("Crop Radius", value: "\(Int(controller.focusRadiusMeters * 100)) cm")
                        } else {
                            LabeledContent("Crop Radius", value: "Full Area (No Focus Point)")
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        generateFile()
                    } label: {
                        HStack {
                            if isExporting {
                                ProgressView().padding(.trailing, 4)
                            }
                            Label(
                                isExporting ? "Refining & Building \(options.format.rawValue)..." : "Build \(options.format.rawValue) File",
                                systemImage: "cube.transparent"
                            )
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isExporting)

                    if let exportedURL {
                        ShareLink(item: exportedURL) {
                            Label("Share via AirDrop, Files, or Apps", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                    }
                }
            }
            .navigationTitle("Refine & Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func generateFile() {
        errorMessage = nil
        isExporting = true
        exportedURL = nil

        let currentOptions = options
        switch source {
        case .objectCapture(let url, _, _):
            Task {
                do {
                    let resultURL = try LidarMeshExporter.export(usdzURL: url, options: currentOptions)
                    exportedURL = resultURL
                } catch {
                    errorMessage = error.localizedDescription
                }
                isExporting = false
            }
        case .roomLidar(let controller):
            let anchors = controller.currentMeshAnchors()
            let filter = controller.currentSpatialFilter
            Task {
                do {
                    let resultURL = try LidarMeshExporter.export(
                        anchors: anchors,
                        filter: filter,
                        options: currentOptions
                    )
                    exportedURL = resultURL
                } catch {
                    errorMessage = error.localizedDescription
                }
                isExporting = false
            }
        }
    }
}
