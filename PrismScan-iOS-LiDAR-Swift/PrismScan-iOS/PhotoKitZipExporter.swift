import Foundation
import SwiftUI
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum PhotoKitExporterError: LocalizedError {
    case noPhotosFound
    case failedToCreateArchive

    var errorDescription: String? {
        switch self {
        case .noPhotosFound:
            return "No captured photos found to package."
        case .failedToCreateArchive:
            return "Could not create the PC Photo Kit ZIP archive."
        }
    }
}

/// Pure-Swift, zero-dependency streaming ZIP Store writer.
/// Streams each entry directly to disk via FileHandle so 80+ high-res photos use minimal RAM.
final class StreamingZipWriter {
    private struct CentralEntry {
        let nameData: Data
        let crc32: UInt32
        let size: UInt32
        let localHeaderOffset: UInt32
    }

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var entries: [CentralEntry] = []

    init(fileURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try fm.removeItem(at: fileURL)
        }
        guard fm.createFile(atPath: fileURL.path, contents: nil) else {
            throw PhotoKitExporterError.failedToCreateArchive
        }
        self.handle = try FileHandle(forWritingTo: fileURL)
    }

    func addEntry(name: String, data: Data) throws {
        let nameData = Data(name.utf8)
        let crc = Self.computeCRC32(data)
        let size = UInt32(truncatingIfNeeded: data.count)
        let localOffset = UInt32(truncatingIfNeeded: offset)

        var header = Data(capacity: 30 + nameData.count)
        header.appendLE(UInt32(0x04034b50)) // Local file header signature
        header.appendLE(UInt16(20))         // Version needed
        header.appendLE(UInt16(0))          // Flags
        header.appendLE(UInt16(0))          // Compression: 0 (Store)
        header.appendLE(UInt16(0))          // Mod time
        header.appendLE(UInt16(0))          // Mod date
        header.appendLE(crc)
        header.appendLE(size)
        header.appendLE(size)
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))          // Extra length
        header.append(nameData)

        try handle.write(contentsOf: header)
        try handle.write(contentsOf: data)
        offset += UInt64(header.count + data.count)

        entries.append(CentralEntry(
            nameData: nameData,
            crc32: crc,
            size: size,
            localHeaderOffset: localOffset
        ))
    }

    func finish() throws {
        let cdOffset = UInt32(truncatingIfNeeded: offset)
        var cdSize: UInt64 = 0

        for entry in entries {
            var cd = Data(capacity: 46 + entry.nameData.count)
            cd.appendLE(UInt32(0x02014b50)) // Central directory signature
            cd.appendLE(UInt16(20))         // Version made by
            cd.appendLE(UInt16(20))         // Version needed
            cd.appendLE(UInt16(0))          // Flags
            cd.appendLE(UInt16(0))          // Store
            cd.appendLE(UInt16(0))          // Mod time
            cd.appendLE(UInt16(0))          // Mod date
            cd.appendLE(entry.crc32)
            cd.appendLE(entry.size)
            cd.appendLE(entry.size)
            cd.appendLE(UInt16(entry.nameData.count))
            cd.appendLE(UInt16(0))          // Extra
            cd.appendLE(UInt16(0))          // Comment
            cd.appendLE(UInt16(0))          // Disk start
            cd.appendLE(UInt16(0))          // Internal attrs
            cd.appendLE(UInt32(0))          // External attrs
            cd.appendLE(entry.localHeaderOffset)
            cd.append(entry.nameData)

            try handle.write(contentsOf: cd)
            cdSize += UInt64(cd.count)
        }

        var eocd = Data(capacity: 22)
        eocd.appendLE(UInt32(0x06054b50)) // End of central directory signature
        eocd.appendLE(UInt16(0))          // Disk number
        eocd.appendLE(UInt16(0))          // Start disk
        eocd.appendLE(UInt16(entries.count))
        eocd.appendLE(UInt16(entries.count))
        eocd.appendLE(UInt32(truncatingIfNeeded: cdSize))
        eocd.appendLE(cdOffset)
        eocd.appendLE(UInt16(0))          // Comment length

        try handle.write(contentsOf: eocd)
        try handle.close()
    }

    private static func computeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for b in bytes {
                let idx = Int((crc ^ UInt32(b)) & 0xFF)
                crc = crcTable[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

enum PhotoKitZipExporter {
    /// Packages all captured images + optional Vision masks into a desktop-ready ZIP for
    /// NVIDIA CUDA photogrammetry tools (RealityCapture / RealityScan, Meshroom, COLMAP).
    static func buildPCPhotoKitZip(
        from imagesDirectory: URL,
        kitName: String = "PrismScan_PC_PhotoKit",
        includeRawHEIC: Bool = true,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) throws -> URL {
        let fm = FileManager.default
        let allFiles = try fm.contentsOfDirectory(
            at: imagesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        let imageExtensions: Set<String> = ["heic", "jpg", "jpeg", "png"]
        let photoFiles = allFiles.filter { url in
            let ext = url.pathExtension.lowercased()
            let stem = url.deletingPathExtension().lastPathComponent
            return imageExtensions.contains(ext) && !stem.hasSuffix("_mask")
        }

        guard !photoFiles.isEmpty else {
            throw PhotoKitExporterError.noPhotosFound
        }

        let cleanName = kitName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        let finalName = cleanName.isEmpty ? "PrismScan_PC_PhotoKit" : cleanName
        let zipURL = fm.temporaryDirectory
            .appendingPathComponent(finalName)
            .appendingPathExtension("zip")

        let writer = try StreamingZipWriter(fileURL: zipURL)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])

        let readme = """
        PrismScan Desktop Photogrammetry Kit (RTX / CUDA Ready)
        =======================================================
        Captured photos: \(photoFiles.count)

        Folder layout:
        - photos/shot_XXXX.jpg           -> Upright 95%-quality sRGB JPEGs with camera EXIF focal length
        - photos/shot_XXXX.jpg.mask.png  -> Matching 8-bit masks formatted for RealityCapture / RealityScan
        - masks/shot_XXXX_mask.png       -> Matching 8-bit masks formatted for Meshroom / COLMAP
        - raw_heic/                      -> Original Apple HEIC photos (includes embedded LiDAR depth)

        Quick Start on Windows (NVIDIA RTX 5070 / 3070):
        1. RealityCapture / RealityScan (Fastest CUDA turntable engine):
           - Unzip this folder and drag the entire `photos/` folder into RealityCapture.
           - RealityCapture automatically detects the `.jpg.mask.png` turntable masks!
           - Click: Align Images -> Normal / High Detail Model -> Simplify / Smooth -> Export STL or OBJ.

        2. Meshroom (Free & Open-Source):
           - Drag `photos/` (JPEGs only) into Meshroom.
           - In DepthMap / Meshing, enable masks pointing to the `masks/` folder, then click Start.
        """
        let maskedCount = photoFiles.reduce(0) { count, photoURL in
            let stem = photoURL.deletingPathExtension().lastPathComponent
            let maskURL = imagesDirectory.appendingPathComponent("\(stem)_mask.png")
            return count + (fm.fileExists(atPath: maskURL.path) ? 1 : 0)
        }

        let isoDate = ISO8601DateFormatter().string(from: Date())
        let manifest: [String: Any] = [
            "schema": "prismscan.pc_photo_kit.v1",
            "kitName": finalName,
            "createdAt": isoDate,
            "photoCount": photoFiles.count,
            "maskedCount": maskedCount,
            "includeRawHEIC": includeRawHEIC,
            "directories": [
                "photos": "photos/",
                "masksMeshroom": "masks/",
                "rawHeic": "raw_heic/"
            ],
            "realityCaptureMaskSuffix": ".jpg.mask.png",
            "meshroomMaskSuffix": "_mask.png"
        ]
        if let manifestData = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
            try writer.addEntry(name: "manifest.json", data: manifestData)
        }

        try writer.addEntry(name: "PC_README.txt", data: Data(readme.utf8))

        for (index, photoURL) in photoFiles.enumerated() {
            autoreleasepool {
                let stem = photoURL.deletingPathExtension().lastPathComponent
                let maskCandidateURL = imagesDirectory.appendingPathComponent("\(stem)_mask.png")
                let hasMask = fm.fileExists(atPath: maskCandidateURL.path)

                if let rawData = try? Data(contentsOf: photoURL) {
                    // Preserve original HEIC with LiDAR depth when requested
                    if includeRawHEIC && photoURL.pathExtension.lowercased() == "heic" {
                        try? writer.addEntry(name: "raw_heic/\(photoURL.lastPathComponent)", data: rawData)
                    }

                    // Convert to universal upright JPEG (preserving EXIF focal length / lens metadata)
                    if let jpegData = convertToUprightJPEG(from: rawData, ciContext: ciContext) {
                        try? writer.addEntry(name: "photos/\(stem).jpg", data: jpegData)
                    } else {
                        try? writer.addEntry(name: "photos/\(photoURL.lastPathComponent)", data: rawData)
                    }
                }

                // Write upright 8-bit grayscale mask in both RealityCapture & Meshroom conventions
                if hasMask, let maskRaw = try? Data(contentsOf: maskCandidateURL) {
                    let uprightMask = convertMaskToUprightPNG(from: maskRaw, ciContext: ciContext) ?? maskRaw
                    try? writer.addEntry(name: "photos/\(stem).jpg.mask.png", data: uprightMask)
                    try? writer.addEntry(name: "masks/\(stem)_mask.png", data: uprightMask)
                }
            }

            let progress = Double(index + 1) / Double(photoFiles.count)
            progressHandler(progress)
        }

        try writer.finish()
        return zipURL
    }

    private static func convertToUprightJPEG(from data: Data, ciContext: CIContext) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawCG = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let exifRaw = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: exifRaw) ?? .up

        let uprightCI = CIImage(cgImage: rawCG).oriented(orientation)
        guard let uprightCG = ciContext.createCGImage(uprightCI, from: uprightCI.extent) else {
            return nil
        }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        // Preserve EXIF focal length & TIFF camera model while setting Orientation = 1 (upright)
        var destProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyOrientation: 1
        ]
        if let exifDict = props[kCGImagePropertyExifDictionary] {
            destProps[kCGImagePropertyExifDictionary] = exifDict
        }
        if let tiffDict = props[kCGImagePropertyTIFFDictionary] {
            destProps[kCGImagePropertyTIFFDictionary] = tiffDict
        }

        CGImageDestinationAddImage(dest, uprightCG, destProps as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }

    private static func convertMaskToUprightPNG(from data: Data, ciContext: CIContext) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawCG = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let exifRaw = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: exifRaw) ?? .up

        let uprightCI = CIImage(cgImage: rawCG).oriented(orientation)
        guard let uprightGrayCG = ciContext.createCGImage(
            uprightCI,
            from: uprightCI.extent,
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        ) else {
            return nil
        }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let meta: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        CGImageDestinationAddImage(dest, uprightGrayCG, meta as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }
}

// MARK: - PC Photo Kit Export Sheet

struct PCPhotoKitExportSheet: View {
    let imagesDirectory: URL
    let photoCount: Int
    @Environment(\.dismiss) private var dismiss

    @State private var kitName: String = "PrismScan_PC_Kit"
    @State private var includeRawHEIC: Bool = true
    @State private var isPackaging = false
    @State private var progress: Double = 0.0
    @State private var zipURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Archive name", text: $kitName)
                        .onChange(of: kitName) { _, _ in zipURL = nil }
                    Toggle("Include Raw Apple HEIC + Depth", isOn: $includeRawHEIC)
                        .onChange(of: includeRawHEIC) { _, _ in zipURL = nil }
                } header: {
                    Text("Desktop Photogrammetry Kit (RTX / CUDA)")
                } footer: {
                    Text("Exports \(photoCount) upright JPEGs (with EXIF lens data) + matched masks for RealityCapture (.jpg.mask.png) and Meshroom (masks/) so your Windows RTX GPU can build 500k+ triangle meshes.")
                }

                if isPackaging {
                    Section("Packaging ZIP Archive...") {
                        VStack(spacing: 8) {
                            ProgressView(value: progress)
                                .tint(.cyan)
                            Text("\(Int(progress * 100))% — Converting & aligning masks")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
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
                        buildZip()
                    } label: {
                        Label(
                            isPackaging ? "Packaging..." : "Build PC Photo Kit (.zip)",
                            systemImage: "archivebox.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isPackaging)

                    if let zipURL {
                        ShareLink(item: zipURL) {
                            Label("Send ZIP to Windows PC (Files / iCloud / Share)", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                    }
                }
            }
            .navigationTitle("Export PC Photo Kit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func buildZip() {
        isPackaging = true
        progress = 0.0
        errorMessage = nil
        zipURL = nil

        let dir = imagesDirectory
        let name = kitName
        let keepHEIC = includeRawHEIC

        Task.detached(priority: .userInitiated) {
            do {
                let url = try PhotoKitZipExporter.buildPCPhotoKitZip(
                    from: dir,
                    kitName: name,
                    includeRawHEIC: keepHEIC,
                    progressHandler: { fraction in
                        Task { @MainActor in
                            self.progress = fraction
                        }
                    }
                )
                await MainActor.run {
                    self.zipURL = url
                    self.isPackaging = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isPackaging = false
                }
            }
        }
    }
}
