import Foundation
import simd

struct ARSceneExtras: Sendable {
    /// The oriented view and aspect-fill projection already match the marker viewport.
    /// Convert clip X/Y to top-left picture coordinates, keeping w = -camera Z in metres.
    static func roomToPicture(view: simd_float4x4, projection: simd_float4x4) -> simd_float4x4 {
        let clipToPicture = simd_float4x4(rows: [
            SIMD4(0.5, 0, 0, 0.5),
            SIMD4(0, -0.5, 0, 0.5),
            SIMD4(0, 0, 1, 0),
            SIMD4(0, 0, 0, 1)
        ])
        return clipToPicture * projection * view
    }

    struct Plane: Encodable, Sendable {
        enum Alignment: String, Encodable, Sendable {
            case horizontal, vertical
        }

        enum Classification: String, Encodable, Sendable {
            case floor, wall, ceiling, table, seat, window, door
            case unclassified = "none"
        }

        let id: UUID
        let alignment: Alignment
        let classification: Classification?
        let transform: [Float]
        let center: [Float]
        let width: Float
        let height: Float
        let rotationY: Float

        init?(
            id: UUID, alignment: Alignment, classification: Classification?,
            transform: simd_float4x4, center: SIMD3<Float>, width: Float, height: Float, rotationY: Float
        ) {
            let columns = (0..<4).flatMap { column in (0..<4).map { transform[column][$0] } }
            guard columns.allSatisfy(\.isFinite), center.x.isFinite, center.y.isFinite, center.z.isFinite,
                  width.isFinite, height.isFinite, rotationY.isFinite else { return nil }
            self.id = id
            self.alignment = alignment
            self.classification = classification
            self.transform = columns
            self.center = [center.x, center.y, center.z]
            self.width = width
            self.height = height
            self.rotationY = rotationY
        }
    }

    private struct PlaneList: Encodable {
        let space = "arkit_world_y_up_m"
        let planes: [Plane]
    }

    private var indices: [UInt64: Int] = [:]
    private(set) var points: [SIMD3<Float>] = []
    var planes: [Plane] = []

    mutating func accumulate(identifiers: [UInt64], positions: [SIMD3<Float>]) {
        for (id, point) in zip(identifiers, positions) {
            guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { continue }
            if let index = indices[id] {
                points[index] = point
            } else if points.count < 200_000 {
                indices[id] = points.count
                points.append(point)
            }
        }
    }

    func featurePointsPLY() -> Data {
        let header = """
        ply
        format binary_little_endian 1.0
        comment metres, same ARKit world space as path.csv
        element vertex \(points.count)
        property float x
        property float y
        property float z
        end_header

        """
        // SIMD3<Float> has a padded fourth lane; PLY vertices are exactly 12 bytes.
        var xyz: [UInt32] = []
        xyz.reserveCapacity(points.count * 3)
        for p in points {
            xyz.append(p.x.bitPattern.littleEndian)
            xyz.append(p.y.bitPattern.littleEndian)
            xyz.append(p.z.bitPattern.littleEndian)
        }
        var data = Data(header.utf8)
        xyz.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    func planesJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(PlaneList(planes: planes))
    }

    func write(to directory: URL) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            var errors: [String] = []
            if !points.isEmpty {
                do {
                    try featurePointsPLY().write(to: directory.appending(path: "feature_points.ply"), options: .atomic)
                } catch {
                    errors.append("feature_points.ply: \(error.localizedDescription)")
                }
            }
            if !planes.isEmpty {
                do {
                    try planesJSON().write(to: directory.appending(path: "planes.json"), options: .atomic)
                } catch {
                    errors.append("planes.json: \(error.localizedDescription)")
                }
            }
            return errors
        }.value
    }
}
