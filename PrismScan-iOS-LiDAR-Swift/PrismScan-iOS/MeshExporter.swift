import Foundation
import ARKit
import ModelIO
import MetalKit
import SceneKit
import SceneKit.ModelIO
import simd

enum ScanUseCase: String, CaseIterable, Identifiable {
    case printing = "3D Printing"
    case gaming = "Gaming"
    case modeling = "3D Modeling"
    var id: String { rawValue }

    var defaultFormat: ModelExportFormat {
        switch self {
        case .printing: return .stl
        case .gaming: return .usdz
        case .modeling: return .obj
        }
    }

    var defaultUnit: ExportUnit {
        switch self {
        case .printing: return .mm
        case .gaming: return .m
        case .modeling: return .cm
        }
    }

    var defaultZUp: Bool { self == .printing }
}

enum ModelExportFormat: String, CaseIterable, Identifiable {
    case stl = "STL"
    case obj = "OBJ"
    case ply = "PLY"
    case usda = "USDA"
    case usdz = "USDZ"
    var id: String { rawValue }
    var fileExtension: String { rawValue.lowercased() }
}

enum ExportUnit: String, CaseIterable, Identifiable {
    case mm, cm, m, inch = "in"
    var id: String { rawValue }

    /// ARKit LiDAR vertices are natively in meters.
    var scaleFromMeters: Float {
        switch self {
        case .mm: return 1000.0
        case .cm: return 100.0
        case .m: return 1.0
        case .inch: return 39.3701
        }
    }
}

struct MeshExportOptions {
    var filename: String = "prismscan_lidar"
    var format: ModelExportFormat = .stl
    var unit: ExportUnit = .mm
    var scaleMultiplier: Float = 1.0
    var zUp: Bool = true
    var centerAndGround: Bool = true
}

struct CombinedLidarMesh {
    var vertices: [SIMD3<Float>]
    var triangles: [(UInt32, UInt32, UInt32)]
}

enum MeshExporterError: LocalizedError {
    case emptyScan
    case metalUnavailable
    case usdzWriteFailed

    var errorDescription: String? {
        switch self {
        case .emptyScan: return "No LiDAR geometry captured yet. Move your iPhone around the object first."
        case .metalUnavailable: return "Metal device unavailable for USDZ export."
        case .usdzWriteFailed: return "Could not package USDZ scene file."
        }
    }
}

enum LidarMeshExporter {
    static func extractCombinedMesh(
        from anchors: [ARMeshAnchor],
        options: MeshExportOptions
    ) throws -> CombinedLidarMesh {
        var verts: [SIMD3<Float>] = []
        var tris: [(UInt32, UInt32, UInt32)] = []

        for anchor in anchors {
            let geom = anchor.geometry
            let baseIndex = UInt32(verts.count)

            let vBuf = geom.vertices.buffer.contents()
            for i in 0..<geom.vertices.count {
                let ptr = vBuf.advanced(by: geom.vertices.offset + geom.vertices.stride * i)
                let local = ptr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world4 = anchor.transform * SIMD4<Float>(local, 1.0)
                verts.append(SIMD3<Float>(world4.x, world4.y, world4.z))
            }

            let fBuf = geom.faces.buffer.contents()
            let bytesPerIndex = geom.faces.bytesPerIndex
            let perFace = geom.faces.indexCountPerPrimitive
            for f in 0..<geom.faces.count {
                let facePtr = fBuf.advanced(by: f * perFace * bytesPerIndex)
                let i0: UInt32
                let i1: UInt32
                let i2: UInt32
                if bytesPerIndex == 4 {
                    let typed = facePtr.assumingMemoryBound(to: UInt32.self)
                    i0 = typed[0]; i1 = typed[1]; i2 = typed[2]
                } else {
                    let typed = facePtr.assumingMemoryBound(to: UInt16.self)
                    i0 = UInt32(typed[0]); i1 = UInt32(typed[1]); i2 = UInt32(typed[2])
                }
                tris.append((baseIndex + i0, baseIndex + i1, baseIndex + i2))
            }
        }

        guard !verts.isEmpty, !tris.isEmpty else {
            throw MeshExporterError.emptyScan
        }

        if options.centerAndGround {
            var minV = verts[0]
            var maxV = verts[0]
            for v in verts {
                minV = simd_min(minV, v)
                maxV = simd_max(maxV, v)
            }
            let cx = (minV.x + maxV.x) * 0.5
            let cz = (minV.z + maxV.z) * 0.5
            let minY = minV.y
            for i in verts.indices {
                verts[i] = SIMD3<Float>(verts[i].x - cx, verts[i].y - minY, verts[i].z - cz)
            }
        }

        let scale = options.unit.scaleFromMeters * options.scaleMultiplier
        for i in verts.indices {
            let v = verts[i] * scale
            verts[i] = options.zUp ? SIMD3<Float>(v.x, -v.z, v.y) : v
        }

        return CombinedLidarMesh(vertices: verts, triangles: tris)
    }

    static func export(anchors: [ARMeshAnchor], options: MeshExportOptions) throws -> URL {
        let mesh = try extractCombinedMesh(from: anchors, options: options)
        let cleanName = options.filename
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        let finalName = cleanName.isEmpty ? "prismscan_lidar" : cleanName
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(finalName)
            .appendingPathExtension(options.format.fileExtension)

        switch options.format {
        case .stl:
            try writeBinarySTL(mesh: mesh, to: url)
        case .obj:
            try writeOBJ(mesh: mesh, to: url)
        case .ply:
            try writePLY(mesh: mesh, to: url)
        case .usda:
            try writeUSDA(mesh: mesh, options: options, to: url)
        case .usdz:
            try writeUSDZ(mesh: mesh, to: url)
        }
        return url
    }

    private static func writeBinarySTL(mesh: CombinedLidarMesh, to url: URL) throws {
        var data = Data(capacity: 84 + mesh.triangles.count * 50)
        var header = Data("PrismScan Native iOS LiDAR Binary STL".utf8)
        header.append(Data(count: max(0, 80 - header.count)))
        data.append(header.prefix(80))

        var triCount = UInt32(mesh.triangles.count).littleEndian
        withUnsafeBytes(of: &triCount) { data.append(contentsOf: $0) }

        func appendVec(_ v: SIMD3<Float>) {
            var x = v.x.bitPattern.littleEndian
            var y = v.y.bitPattern.littleEndian
            var z = v.z.bitPattern.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &y) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &z) { data.append(contentsOf: $0) }
        }

        var attr: UInt16 = 0
        for (i0, i1, i2) in mesh.triangles {
            let a = mesh.vertices[Int(i0)]
            let b = mesh.vertices[Int(i1)]
            let c = mesh.vertices[Int(i2)]
            let n = simd_normalize(simd_cross(b - a, c - a))
            appendVec(n.x.isFinite ? n : SIMD3<Float>(0, 0, 1))
            appendVec(a)
            appendVec(b)
            appendVec(c)
            withUnsafeBytes(of: &attr) { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
    }

    private static func writeOBJ(mesh: CombinedLidarMesh, to url: URL) throws {
        var lines: [String] = ["# PrismScan Native iOS LiDAR Export"]
        lines.reserveCapacity(mesh.vertices.count + mesh.triangles.count + 2)
        for v in mesh.vertices {
            lines.append(String(format: "v %.5f %.5f %.5f", v.x, v.y, v.z))
        }
        for (i0, i1, i2) in mesh.triangles {
            lines.append("f \(i0 + 1) \(i1 + 1) \(i2 + 1)")
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writePLY(mesh: CombinedLidarMesh, to url: URL) throws {
        var lines: [String] = [
            "ply",
            "format ascii 1.0",
            "comment Exported by PrismScan Native iOS LiDAR",
            "element vertex \(mesh.vertices.count)",
            "property float x",
            "property float y",
            "property float z",
            "element face \(mesh.triangles.count)",
            "property list uchar int vertex_indices",
            "end_header"
        ]
        for v in mesh.vertices {
            lines.append(String(format: "%.5f %.5f %.5f", v.x, v.y, v.z))
        }
        for (i0, i1, i2) in mesh.triangles {
            lines.append("3 \(i0) \(i1) \(i2)")
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writeUSDA(mesh: CombinedLidarMesh, options: MeshExportOptions, to url: URL) throws {
        let metersPerUnit: Double = {
            switch options.unit {
            case .mm: return 0.001
            case .cm: return 0.01
            case .m: return 1.0
            case .inch: return 0.0254
            }
        }()
        let pts = mesh.vertices.map { String(format: "(%.5f, %.5f, %.5f)", $0.x, $0.y, $0.z) }.joined(separator: ", ")
        let counts = Array(repeating: "3", count: mesh.triangles.count).joined(separator: ", ")
        let indices = mesh.triangles.flatMap { ["\($0.0)", "\($0.1)", "\($0.2)"] }.joined(separator: ", ")

        let usda = """
        #usda 1.0
        (
            defaultPrim = "LidarScan"
            metersPerUnit = \(metersPerUnit)
            upAxis = "\(options.zUp ? "Z" : "Y")"
        )

        def Mesh "LidarScan"
        {
            int[] faceVertexCounts = [\(counts)]
            int[] faceVertexIndices = [\(indices)]
            point3f[] points = [\(pts)]
            uniform token subdivisionScheme = "none"
        }
        """
        try usda.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writeUSDZ(mesh: CombinedLidarMesh, to url: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MeshExporterError.metalUnavailable
        }
        let allocator = MTKMeshBufferAllocator(device: device)
        let vertexData = mesh.vertices.withUnsafeBytes { Data($0) }
        let vertexBuffer = allocator.newBuffer(with: vertexData, type: .vertex)

        var flatIndices: [UInt32] = []
        flatIndices.reserveCapacity(mesh.triangles.count * 3)
        for (a, b, c) in mesh.triangles {
            flatIndices.append(a); flatIndices.append(b); flatIndices.append(c)
        }
        let indexData = flatIndices.withUnsafeBytes { Data($0) }
        let indexBuffer = allocator.newBuffer(with: indexData, type: .index)

        let submesh = MDLSubmesh(
            indexBuffer: indexBuffer,
            indexCount: flatIndices.count,
            indexType: .uInt32,
            geometryType: .triangles,
            material: nil
        )
        let desc = MDLVertexDescriptor()
        desc.attributes[0] = MDLVertexAttribute(
            name: MDLVertexAttributePosition,
            format: .float3,
            offset: 0,
            bufferIndex: 0
        )
        desc.layouts[0] = MDLVertexBufferLayout(stride: MemoryLayout<SIMD3<Float>>.stride)

        let mdlMesh = MDLMesh(
            vertexBuffer: vertexBuffer,
            vertexCount: mesh.vertices.count,
            descriptor: desc,
            submeshes: [submesh]
        )
        let asset = MDLAsset(bufferAllocator: allocator)
        asset.add(mdlMesh)

        let scene = SCNScene(mdlAsset: asset)
        let ok = scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
        if !ok {
            throw MeshExporterError.usdzWriteFailed
        }
    }
}
