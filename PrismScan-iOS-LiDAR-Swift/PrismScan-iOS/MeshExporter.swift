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

    /// Native RealityKit / ARKit geometry is in meters.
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
    var filename: String = "prismscan_object"
    var format: ModelExportFormat = .stl
    var unit: ExportUnit = .mm
    var scaleMultiplier: Float = 1.0
    var zUp: Bool = true
    var centerAndGround: Bool = true

    // Small-geometry & thin-wall refinement controls
    var removeFloatingIslands: Bool = true
    var taubinSmoothPasses: Int = 2
    var preserveSharpEdges: Bool = true
    var keepOriginalUSDZTextures: Bool = true
}

struct MeshInspectionStats {
    var triangles: Int
    var vertices: Int
    /// Physical bounding box (Width X, Height Y, Depth Z) in millimeters
    var sizeMM: SIMD3<Float>

    static let empty = MeshInspectionStats(triangles: 0, vertices: 0, sizeMM: .zero)

    var formattedDimensionsMM: String {
        guard sizeMM.x > 0 || sizeMM.y > 0 || sizeMM.z > 0 else { return "—" }
        return String(format: "%.1f × %.1f × %.1f mm", sizeMM.x, sizeMM.z, sizeMM.y)
    }
}

struct CombinedLidarMesh {
    var vertices: [SIMD3<Float>]
    var triangles: [(UInt32, UInt32, UInt32)]
}

enum MeshExporterError: LocalizedError {
    case emptyScan
    case filteredOutAllGeometry
    case usdzReadFailed
    case metalUnavailable
    case usdzWriteFailed

    var errorDescription: String? {
        switch self {
        case .emptyScan:
            return "No 3D geometry captured yet. Scan an object first."
        case .filteredOutAllGeometry:
            return "Your spatial crop radius or surface filter removed all triangles. Increase the focus radius or tap directly on the object."
        case .usdzReadFailed:
            return "Could not read geometry from the reconstructed USDZ model."
        case .metalUnavailable:
            return "Metal device unavailable for USDZ export."
        case .usdzWriteFailed:
            return "Could not package USDZ scene file."
        }
    }
}

private struct VertexGridKey: Hashable {
    let x: Int32
    let y: Int32
    let z: Int32
}

enum LidarMeshExporter {
    // MARK: - Classification & Spatial Filtering Helpers

    private static func faceClassification(for geom: ARMeshGeometry, faceIndex: Int) -> ARMeshClassification? {
        guard let classification = geom.classification, faceIndex < classification.count else {
            return nil
        }
        let ptr = classification.buffer.contents()
            .advanced(by: classification.offset + classification.stride * faceIndex)
        let raw = ptr.assumingMemoryBound(to: UInt8.self).pointee
        return ARMeshClassification(rawValue: Int(raw))
    }

    private static func shouldExclude(
        classification: ARMeshClassification?,
        filter: LidarSpatialFilter
    ) -> Bool {
        guard let cls = classification else { return false }
        if filter.excludeRoomSurfaces {
            switch cls {
            case .floor, .wall, .ceiling, .door, .window:
                return true
            default:
                break
            }
        }
        if filter.excludeFurnitureSurfaces {
            switch cls {
            case .table, .seat:
                return true
            default:
                break
            }
        }
        return false
    }

    static func estimateFilteredFaceCount(
        anchors: [ARMeshAnchor],
        filter: LidarSpatialFilter
    ) -> Int {
        var kept = 0
        let radiusSq = filter.focusRadiusMeters * filter.focusRadiusMeters

        for anchor in anchors {
            let geom = anchor.geometry
            let vBuf = geom.vertices.buffer.contents()
            let fBuf = geom.faces.buffer.contents()
            let bytesPerIndex = geom.faces.bytesPerIndex
            let perFace = geom.faces.indexCountPerPrimitive

            if let center = filter.focusCenter {
                let col = anchor.transform.columns.3
                let anchorPos = SIMD3<Float>(col.x, col.y, col.z)
                let dist = simd_distance(anchorPos, center)
                if dist > filter.focusRadiusMeters + 3.0 {
                    continue
                }
            }

            for f in 0..<geom.faces.count {
                if filter.excludeRoomSurfaces || filter.excludeFurnitureSurfaces {
                    let cls = faceClassification(for: geom, faceIndex: f)
                    if shouldExclude(classification: cls, filter: filter) {
                        continue
                    }
                }

                if let center = filter.focusCenter {
                    let facePtr = fBuf.advanced(by: f * perFace * bytesPerIndex)
                    let i0: Int
                    if bytesPerIndex == 4 {
                        i0 = Int(facePtr.assumingMemoryBound(to: UInt32.self).pointee)
                    } else {
                        i0 = Int(facePtr.assumingMemoryBound(to: UInt16.self).pointee)
                    }
                    let vPtr = vBuf.advanced(by: geom.vertices.offset + geom.vertices.stride * i0)
                    let local = vPtr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                    let world4 = anchor.transform * SIMD4<Float>(local, 1.0)
                    let worldPos = SIMD3<Float>(world4.x, world4.y, world4.z)
                    if simd_distance_squared(worldPos, center) > radiusSq {
                        continue
                    }
                }

                kept += 1
            }
        }
        return kept
    }

    // MARK: - Extract from ARKit LiDAR Anchors (with Spatial Crop + Vertex Compaction)

    static func extractCombinedMesh(
        from anchors: [ARMeshAnchor],
        filter: LidarSpatialFilter?,
        options: MeshExportOptions
    ) throws -> CombinedLidarMesh {
        var compactVerts: [SIMD3<Float>] = []
        var tris: [(UInt32, UInt32, UInt32)] = []
        var sawAnyGeometry = false

        let radiusSq: Float = {
            guard let f = filter else { return .greatestFiniteMagnitude }
            return f.focusRadiusMeters * f.focusRadiusMeters
        }()

        for anchor in anchors {
            let geom = anchor.geometry
            let vertCount = geom.vertices.count
            let faceCount = geom.faces.count
            if vertCount == 0 || faceCount == 0 { continue }
            sawAnyGeometry = true

            var worldVerts = [SIMD3<Float>]()
            worldVerts.reserveCapacity(vertCount)
            let vBuf = geom.vertices.buffer.contents()
            for i in 0..<vertCount {
                let ptr = vBuf.advanced(by: geom.vertices.offset + geom.vertices.stride * i)
                let local = ptr.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world4 = anchor.transform * SIMD4<Float>(local, 1.0)
                worldVerts.append(SIMD3<Float>(world4.x, world4.y, world4.z))
            }

            var remap = [Int](repeating: -1, count: vertCount)
            let fBuf = geom.faces.buffer.contents()
            let bytesPerIndex = geom.faces.bytesPerIndex
            let perFace = geom.faces.indexCountPerPrimitive

            for f in 0..<faceCount {
                if let filter, (filter.excludeRoomSurfaces || filter.excludeFurnitureSurfaces) {
                    let cls = faceClassification(for: geom, faceIndex: f)
                    if shouldExclude(classification: cls, filter: filter) {
                        continue
                    }
                }

                let facePtr = fBuf.advanced(by: f * perFace * bytesPerIndex)
                let i0: Int
                let i1: Int
                let i2: Int
                if bytesPerIndex == 4 {
                    let typed = facePtr.assumingMemoryBound(to: UInt32.self)
                    i0 = Int(typed[0]); i1 = Int(typed[1]); i2 = Int(typed[2])
                } else {
                    let typed = facePtr.assumingMemoryBound(to: UInt16.self)
                    i0 = Int(typed[0]); i1 = Int(typed[1]); i2 = Int(typed[2])
                }

                guard i0 < vertCount, i1 < vertCount, i2 < vertCount else { continue }

                if let center = filter?.focusCenter {
                    let centroid = (worldVerts[i0] + worldVerts[i1] + worldVerts[i2]) / 3.0
                    if simd_distance_squared(centroid, center) > radiusSq {
                        continue
                    }
                }

                func compactIndex(_ oldIdx: Int) -> UInt32 {
                    if remap[oldIdx] == -1 {
                        remap[oldIdx] = compactVerts.count
                        compactVerts.append(worldVerts[oldIdx])
                    }
                    return UInt32(remap[oldIdx])
                }

                let n0 = compactIndex(i0)
                let n1 = compactIndex(i1)
                let n2 = compactIndex(i2)
                tris.append((n0, n1, n2))
            }
        }

        if !sawAnyGeometry {
            throw MeshExporterError.emptyScan
        }
        guard !compactVerts.isEmpty, !tris.isEmpty else {
            throw MeshExporterError.filteredOutAllGeometry
        }

        return finalizeMesh(vertices: compactVerts, triangles: tris, options: options)
    }

    // MARK: - Extract from Object Capture USDZ

    static func inspectUSDZStats(at url: URL) -> MeshInspectionStats {
        let rawOpts = MeshExportOptions(
            unit: .m,
            scaleMultiplier: 1.0,
            zUp: false,
            centerAndGround: false,
            removeFloatingIslands: false,
            taubinSmoothPasses: 0,
            preserveSharpEdges: false
        )
        guard let mesh = try? extractCombinedMesh(fromUSDZ: url, options: rawOpts),
              let first = mesh.vertices.first else {
            return .empty
        }
        var minV = first
        var maxV = first
        for v in mesh.vertices {
            minV = simd_min(minV, v)
            maxV = simd_max(maxV, v)
        }
        let spanMM = (maxV - minV) * 1000.0
        return MeshInspectionStats(
            triangles: mesh.triangles.count,
            vertices: mesh.vertices.count,
            sizeMM: spanMM
        )
    }

    static func extractCombinedMesh(
        fromUSDZ url: URL,
        options: MeshExportOptions
    ) throws -> CombinedLidarMesh {
        guard let scene = try? SCNScene(url: url, options: nil) else {
            throw MeshExporterError.usdzReadFailed
        }

        var verts: [SIMD3<Float>] = []
        var tris: [(UInt32, UInt32, UInt32)] = []

        func visit(node: SCNNode) {
            if let geometry = node.geometry,
               let vSource = geometry.sources(for: .vertex).first {
                let baseIndex = UInt32(verts.count)
                let worldTransform = node.simdWorldTransform
                let vCount = vSource.vectorCount
                let offset = vSource.dataOffset
                let stride = vSource.dataStride
                let bpc = vSource.bytesPerComponent

                vSource.data.withUnsafeBytes { raw in
                    for i in 0..<vCount {
                        let base = offset + i * stride
                        let local: SIMD3<Float>
                        if bpc == 8 {
                            let x = Float(raw.loadUnaligned(fromByteOffset: base, as: Double.self))
                            let y = Float(raw.loadUnaligned(fromByteOffset: base + 8, as: Double.self))
                            let z = Float(raw.loadUnaligned(fromByteOffset: base + 16, as: Double.self))
                            local = SIMD3<Float>(x, y, z)
                        } else {
                            let x = raw.loadUnaligned(fromByteOffset: base, as: Float.self)
                            let y = raw.loadUnaligned(fromByteOffset: base + 4, as: Float.self)
                            let z = raw.loadUnaligned(fromByteOffset: base + 8, as: Float.self)
                            local = SIMD3<Float>(x, y, z)
                        }
                        let w = worldTransform * SIMD4<Float>(local, 1.0)
                        verts.append(SIMD3<Float>(w.x, w.y, w.z))
                    }
                }

                for element in geometry.elements {
                    let bpi = element.bytesPerIndex
                    let primCount = element.primitiveCount

                    element.data.withUnsafeBytes { raw in
                        func readIdx(atByteOffset byteOffset: Int) -> UInt32 {
                            switch bpi {
                            case 1:
                                return UInt32(raw.loadUnaligned(fromByteOffset: byteOffset, as: UInt8.self))
                            case 2:
                                return UInt32(raw.loadUnaligned(fromByteOffset: byteOffset, as: UInt16.self))
                            default:
                                return raw.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                            }
                        }

                        switch element.primitiveType {
                        case .triangles:
                            for p in 0..<primCount {
                                let pBase = p * 3 * bpi
                                let i0 = readIdx(atByteOffset: pBase)
                                let i1 = readIdx(atByteOffset: pBase + bpi)
                                let i2 = readIdx(atByteOffset: pBase + bpi * 2)
                                if Int(i0) < vCount && Int(i1) < vCount && Int(i2) < vCount {
                                    tris.append((baseIndex + i0, baseIndex + i1, baseIndex + i2))
                                }
                            }
                        case .triangleStrip:
                            for p in 0..<primCount {
                                let i0 = readIdx(atByteOffset: p * bpi)
                                let i1 = readIdx(atByteOffset: (p + 1) * bpi)
                                let i2 = readIdx(atByteOffset: (p + 2) * bpi)
                                if Int(i0) < vCount && Int(i1) < vCount && Int(i2) < vCount {
                                    if p % 2 == 0 {
                                        tris.append((baseIndex + i0, baseIndex + i1, baseIndex + i2))
                                    } else {
                                        tris.append((baseIndex + i1, baseIndex + i0, baseIndex + i2))
                                    }
                                }
                            }
                        case .polygon:
                            var counts: [Int] = []
                            counts.reserveCapacity(primCount)
                            for p in 0..<primCount {
                                counts.append(Int(readIdx(atByteOffset: p * bpi)))
                            }
                            var cursor = primCount * bpi
                            for count in counts {
                                guard count >= 3 else {
                                    cursor += count * bpi
                                    continue
                                }
                                let first = readIdx(atByteOffset: cursor)
                                for k in 1..<(count - 1) {
                                    let b = readIdx(atByteOffset: cursor + k * bpi)
                                    let c = readIdx(atByteOffset: cursor + (k + 1) * bpi)
                                    if Int(first) < vCount && Int(b) < vCount && Int(c) < vCount {
                                        tris.append((baseIndex + first, baseIndex + b, baseIndex + c))
                                    }
                                }
                                cursor += count * bpi
                            }
                        default:
                            break
                        }
                    }
                }
            }

            for child in node.childNodes {
                visit(node: child)
            }
        }

        visit(node: scene.rootNode)

        guard !verts.isEmpty, !tris.isEmpty else {
            throw MeshExporterError.emptyScan
        }

        return finalizeMesh(vertices: verts, triangles: tris, options: options)
    }

    // MARK: - Thin-Wall & Small-Geometry Refinement Pipeline (Pure Swift)

    private static func weldVertices(
        vertices: [SIMD3<Float>],
        triangles: [(UInt32, UInt32, UInt32)],
        toleranceMeters: Float = 0.00015
    ) -> (vertices: [SIMD3<Float>], triangles: [(UInt32, UInt32, UInt32)]) {
        let invTol = 1.0 / toleranceMeters
        var gridMap: [VertexGridKey: Int] = [:]
        gridMap.reserveCapacity(vertices.count)

        var sums: [SIMD3<Float>] = []
        var counts: [Int] = []
        var remap = [Int](repeating: 0, count: vertices.count)

        for i in vertices.indices {
            let v = vertices[i]
            let key = VertexGridKey(
                x: Int32((v.x * invTol).rounded()),
                y: Int32((v.y * invTol).rounded()),
                z: Int32((v.z * invTol).rounded())
            )
            if let existing = gridMap[key] {
                sums[existing] += v
                counts[existing] += 1
                remap[i] = existing
            } else {
                let newIdx = sums.count
                gridMap[key] = newIdx
                sums.append(v)
                counts.append(1)
                remap[i] = newIdx
            }
        }

        var weldedVerts: [SIMD3<Float>] = []
        weldedVerts.reserveCapacity(sums.count)
        for i in sums.indices {
            weldedVerts.append(sums[i] / Float(counts[i]))
        }

        var cleanedTris: [(UInt32, UInt32, UInt32)] = []
        cleanedTris.reserveCapacity(triangles.count)
        for (a, b, c) in triangles {
            let na = UInt32(remap[Int(a)])
            let nb = UInt32(remap[Int(b)])
            let nc = UInt32(remap[Int(c)])
            if na != nb && nb != nc && na != nc {
                cleanedTris.append((na, nb, nc))
            }
        }

        return (weldedVerts, cleanedTris)
    }

    private static func filterFloatingIslands(
        vertices: [SIMD3<Float>],
        triangles: [(UInt32, UInt32, UInt32)]
    ) -> (vertices: [SIMD3<Float>], triangles: [(UInt32, UInt32, UInt32)]) {
        let n = vertices.count
        guard n > 0, !triangles.isEmpty else { return (vertices, triangles) }

        var parent = Array(0..<n)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var cur = x
            while parent[cur] != r {
                let next = parent[cur]
                parent[cur] = r
                cur = next
            }
            return r
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[ra] = rb }
        }

        for (a, b, c) in triangles {
            union(Int(a), Int(b))
            union(Int(b), Int(c))
        }

        var compCounts: [Int: Int] = [:]
        var maxCompSize = 0
        for (a, _, _) in triangles {
            let root = find(Int(a))
            let nextCount = (compCounts[root] ?? 0) + 1
            compCounts[root] = nextCount
            if nextCount > maxCompSize { maxCompSize = nextCount }
        }

        // Discard tiny disconnected noise specks (< 2% of main mesh)
        let threshold = max(24, Int(Float(maxCompSize) * 0.02))
        var remap = [Int](repeating: -1, count: n)
        var outVerts: [SIMD3<Float>] = []
        var outTris: [(UInt32, UInt32, UInt32)] = []
        outVerts.reserveCapacity(n)
        outTris.reserveCapacity(triangles.count)

        func mapVert(_ idx: Int) -> UInt32 {
            if remap[idx] == -1 {
                remap[idx] = outVerts.count
                outVerts.append(vertices[idx])
            }
            return UInt32(remap[idx])
        }

        for (a, b, c) in triangles {
            let root = find(Int(a))
            if (compCounts[root] ?? 0) >= threshold {
                outTris.append((mapVert(Int(a)), mapVert(Int(b)), mapVert(Int(c))))
            }
        }

        if outTris.isEmpty { return (vertices, triangles) }
        return (outVerts, outTris)
    }

    /// Volume-preserving, edge-aware Taubin smoothing (lambda = +0.33, mu = -0.34).
    /// Removes high-frequency scan ripple without shrinking thin walls or rounding crisp rims.
    private static func taubinSmooth(
        vertices: [SIMD3<Float>],
        triangles: [(UInt32, UInt32, UInt32)],
        passes: Int,
        preserveSharpEdges: Bool
    ) -> [SIMD3<Float>] {
        let vCount = vertices.count
        guard passes > 0, vCount > 3, !triangles.isEmpty else { return vertices }

        // Build adjacency sets per vertex
        var neighbors = [Set<Int>](repeating: [], count: vCount)
        var incidentNormals = [[SIMD3<Float>]](repeating: [], count: preserveSharpEdges ? vCount : 0)

        for (a, b, c) in triangles {
            let ia = Int(a), ib = Int(b), ic = Int(c)
            neighbors[ia].insert(ib); neighbors[ia].insert(ic)
            neighbors[ib].insert(ia); neighbors[ib].insert(ic)
            neighbors[ic].insert(ia); neighbors[ic].insert(ib)

            if preserveSharpEdges {
                let nVec = simd_cross(vertices[ib] - vertices[ia], vertices[ic] - vertices[ia])
                let lenSq = simd_length_squared(nVec)
                if lenSq > 1e-14 {
                    let unitN = nVec / sqrt(lenSq)
                    incidentNormals[ia].append(unitN)
                    incidentNormals[ib].append(unitN)
                    incidentNormals[ic].append(unitN)
                }
            }
        }

        // Compute per-vertex edge-preservation factor (keeps sharp rims & thin-wall corners crisp)
        var weights = [Float](repeating: 1.0, count: vCount)
        if preserveSharpEdges {
            for i in 0..<vCount {
                let norms = incidentNormals[i]
                if norms.count >= 2 {
                    let ref = norms[0]
                    var minDot: Float = 1.0
                    for k in 1..<norms.count {
                        let d = simd_dot(ref, norms[k])
                        if d < minDot { minDot = d }
                    }
                    // Crease angle > ~38 degrees (cos(38°) ≈ 0.78): strongly damp movement
                    if minDot < 0.78 {
                        weights[i] = 0.14
                    } else if minDot < 0.90 {
                        weights[i] = 0.45
                    }
                }
            }
        }

        let neighborLists = neighbors.map { Array($0) }
        var current = vertices
        var next = vertices

        func step(factor: Float) {
            for i in 0..<vCount {
                let nbrs = neighborLists[i]
                if nbrs.isEmpty {
                    next[i] = current[i]
                    continue
                }
                var avg = SIMD3<Float>(0, 0, 0)
                for nb in nbrs {
                    avg += current[nb]
                }
                avg /= Float(nbrs.count)
                let delta = avg - current[i]
                next[i] = current[i] + delta * (factor * weights[i])
            }
            swap(&current, &next)
        }

        let clampedPasses = min(max(passes, 1), 6)
        for _ in 0..<clampedPasses {
            step(factor: 0.33)   // Smooth ripple
            step(factor: -0.34)  // Re-inflate to preserve thin-wall thickness & exact dimensions
        }

        return current
    }

    private static func pruneDegenerateTriangles(
        vertices: [SIMD3<Float>],
        triangles: [(UInt32, UInt32, UInt32)]
    ) -> [(UInt32, UInt32, UInt32)] {
        triangles.filter { (a, b, c) in
            let va = vertices[Int(a)]
            let vb = vertices[Int(b)]
            let vc = vertices[Int(c)]
            let areaSq = simd_length_squared(simd_cross(vb - va, vc - va))
            return areaSq > 1e-14
        }
    }

    // MARK: - Shared Normalization, Refinement, Scaling & File Writers

    private static func finalizeMesh(
        vertices rawVertices: [SIMD3<Float>],
        triangles rawTriangles: [(UInt32, UInt32, UInt32)],
        options: MeshExportOptions
    ) -> CombinedLidarMesh {
        var verts = rawVertices
        var tris = rawTriangles

        // Run seam welding + noise removal + thin-wall-safe Taubin smoothing when requested
        if options.removeFloatingIslands || options.taubinSmoothPasses > 0 {
            let welded = weldVertices(vertices: verts, triangles: tris)
            verts = welded.vertices
            tris = welded.triangles

            if options.removeFloatingIslands {
                let cleaned = filterFloatingIslands(vertices: verts, triangles: tris)
                verts = cleaned.vertices
                tris = cleaned.triangles
            }

            if options.taubinSmoothPasses > 0 {
                verts = taubinSmooth(
                    vertices: verts,
                    triangles: tris,
                    passes: options.taubinSmoothPasses,
                    preserveSharpEdges: options.preserveSharpEdges
                )
            }

            tris = pruneDegenerateTriangles(vertices: verts, triangles: tris)
        }

        if options.centerAndGround, let first = verts.first {
            var minV = first
            var maxV = first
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

    private static func outputURL(for options: MeshExportOptions) -> URL {
        let cleanName = options.filename
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        let finalName = cleanName.isEmpty ? "prismscan_object" : cleanName
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(finalName)
            .appendingPathExtension(options.format.fileExtension)
    }

    static func export(
        usdzURL: URL,
        options: MeshExportOptions
    ) throws -> URL {
        let destination = outputURL(for: options)

        // Preserve full PBR photo textures when exporting the Object Capture model as USDZ
        if options.format == .usdz && options.keepOriginalUSDZTextures && options.unit == .m && abs(options.scaleMultiplier - 1.0) < 0.001 && !options.zUp {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: usdzURL, to: destination)
            return destination
        }

        let mesh = try extractCombinedMesh(fromUSDZ: usdzURL, options: options)
        try write(mesh: mesh, options: options, to: destination)
        return destination
    }

    static func export(
        anchors: [ARMeshAnchor],
        filter: LidarSpatialFilter?,
        options: MeshExportOptions
    ) throws -> URL {
        let mesh = try extractCombinedMesh(from: anchors, filter: filter, options: options)
        let destination = outputURL(for: options)
        try write(mesh: mesh, options: options, to: destination)
        return destination
    }

    private static func write(mesh: CombinedLidarMesh, options: MeshExportOptions, to url: URL) throws {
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
    }

    private static func writeBinarySTL(mesh: CombinedLidarMesh, to url: URL) throws {
        var data = Data(capacity: 84 + mesh.triangles.count * 50)
        var header = Data("PrismScan Native iOS 3D Scanner Binary STL".utf8)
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
        var lines: [String] = ["# PrismScan Native iOS 3D Export"]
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
            "comment Exported by PrismScan Native iOS",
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
            defaultPrim = "PrismScanMesh"
            metersPerUnit = \(metersPerUnit)
            upAxis = "\(options.zUp ? "Z" : "Y")"
        )

        def Mesh "PrismScanMesh"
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
