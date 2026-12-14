import SwiftUI

struct ExportShareView: View {
    @ObservedObject var controller: LidarScanController
    @Environment(\.dismiss) private var dismiss

    @State private var useCase: ScanUseCase = .printing
    @State private var options = MeshExportOptions()
    @State private var exportedURL: URL?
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
                    Picker("File Format", selection: $options.format) {
                        ForEach(ModelExportFormat.allCases) { fmt in
                            Text(fmt.rawValue).tag(fmt)
                        }
                    }
                    Picker("Units", selection: $options.unit) {
                        ForEach(ExportUnit.allCases) { unit in
                            Text(unit.rawValue).tag(unit)
                        }
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Scale")
                            Spacer()
                            Text("\(Int(options.scaleMultiplier * 100))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $options.scaleMultiplier, in: 0.25...2.5, step: 0.05)
                    }
                    Toggle("Z-Up (Slicers / CAD)", isOn: $options.zUp)
                    Toggle("Center & Ground Floor", isOn: $options.centerAndGround)
                }

                Section("Captured LiDAR Mesh") {
                    LabeledContent("Triangles", value: controller.triangleCount.formatted())
                    LabeledContent("Vertices", value: controller.vertexCount.formatted())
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
                        Label("Build \(options.format.rawValue) File", systemImage: "cube.transparent")
                            .frame(maxWidth: .infinity)
                    }

                    if let exportedURL {
                        ShareLink(item: exportedURL) {
                            Label("Share via AirDrop, Files, or Apps", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                    }
                }
            }
            .navigationTitle("Export & Share")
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
        do {
            let anchors = controller.currentMeshAnchors()
            exportedURL = try LidarMeshExporter.export(anchors: anchors, options: options)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
