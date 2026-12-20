import CoreML
import CoreVideo
import Foundation
import Vision

/// Distances estimées par l'IA à partir d'une seule image (Depth Anything V2 Small),
/// pour une caméra sans LiDAR : les lunettes Ray-Ban Meta.
///
/// Le modèle donne une « proximité » relative (1 = le point le plus proche de l'image),
/// pas des mètres. On s'en sert comme d'une échelle : le sol vu en bas de l'image
/// est à une distance connue quand on regarde droit devant (réglée par la calibration).
/// Distance d'un point ≈ distance du sol × proximité du sol ÷ proximité du point.
final class MonocularDepthEstimator {
    /// Bande verticale où l'on cherche les obstacles (0 = haut de l'image, 1 = bas) :
    /// du niveau de la tête jusqu'au-dessus du sol. Le sol tout proche reste le travail de la canne.
    static let obstacleBand: ClosedRange<Float> = 0.25...0.78
    /// Le sol, en bas au centre, qui sert d'échelle.
    static let floorRows: ClosedRange<Float> = 0.9...0.99
    static let floorColumns: ClosedRange<Float> = 0.35...0.65

    static let maxRange: Float = 5

    struct Output {
        var reading: DepthReading
        /// Proximité de ce qui est dans le viseur, et du sol (pour la calibration).
        var centerProximity: Float
        var floorProximity: Float
    }

    private let request: VNCoreMLRequest?
    private let lock = NSLock()
    private var _floorDistance: Float

    var isAvailable: Bool { request != nil }

    /// Distance (m) du sol vu en bas de l'image quand on regarde droit devant.
    var floorDistance: Float {
        get { lock.lock(); defer { lock.unlock() }; return _floorDistance }
        set {
            lock.lock(); _floorDistance = newValue; lock.unlock()
            UserDefaults.standard.set(newValue, forKey: "glassesFloorDistance")
        }
    }

    init() {
        let saved = UserDefaults.standard.float(forKey: "glassesFloorDistance")
        _floorDistance = saved > 0 ? saved : 1.6

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all  // Neural Engine
        if let model = try? DepthAnythingV2SmallF16(configuration: configuration).model,
           let visionModel = try? VNCoreMLModel(for: model) {
            let request = VNCoreMLRequest(model: visionModel)
            request.imageCropAndScaleOption = .scaleFill
            self.request = request
        } else {
            request = nil
        }
    }

    /// À appeler depuis un seul fil à la fois.
    func estimate(_ image: CGImage) -> Output? {
        guard let request = request else { return nil }
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        do { try handler.perform([request]) } catch { return nil }
        guard let map = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer else { return nil }
        return analyze(map)
    }

    /// L'utilisateur vise un objet à `distance` mètres et appuie sur « Calibrer ».
    func calibrate(with output: Output, distance: Float = 1.0) {
        guard output.floorProximity > 0.01 else { return }
        let value = distance * output.centerProximity / output.floorProximity
        floorDistance = min(5, max(0.5, value))
    }

    private func analyze(_ map: CVPixelBuffer) -> Output? {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent16Half,
              let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        func value(_ x: Int, _ y: Int) -> Float {
            Float(base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float16.self)[x])
        }
        func rows(_ r: ClosedRange<Float>) -> StrideTo<Int> {
            stride(from: Int(r.lowerBound * Float(height)), to: min(height, Int(r.upperBound * Float(height))), by: 2)
        }

        // 1. L'échelle : la proximité du sol, juste devant les pieds.
        var floor: [Float] = []
        let floorX0 = Int(Self.floorColumns.lowerBound * Float(width))
        let floorX1 = Int(Self.floorColumns.upperBound * Float(width))
        for y in rows(Self.floorRows) {
            for x in stride(from: floorX0, to: floorX1, by: 3) { floor.append(value(x, y)) }
        }
        guard let floorProximity = Self.percentile(floor, 0.5), floorProximity > 0.01 else { return nil }
        let scale = floorDistance * floorProximity

        // 2. Ce qui est le plus proche dans chaque zone (gauche, viseur, droite).
        var samples: [Zone: [Float]] = [.left: [], .center: [], .right: []]
        for y in rows(Self.obstacleBand) {
            for x in stride(from: 0, to: width, by: 2) {
                let u = (Float(x) + 0.5) / Float(width)
                samples[Zone.at(u: u)]!.append(value(x, y))
            }
        }
        var distances: [Zone: Float] = [:]
        var centerProximity: Float = 0
        for (zone, values) in samples {
            // Le 92e percentile : les points les plus proches, sans le bruit isolé.
            guard let proximity = Self.percentile(values, 0.92), proximity > 0.01 else {
                distances[zone] = .infinity
                continue
            }
            if zone == .center { centerProximity = proximity }
            let d = scale / proximity
            distances[zone] = d < Self.maxRange ? d : .infinity
        }
        return Output(
            reading: DepthReading(distances: distances, source: .monocularAI),
            centerProximity: centerProximity,
            floorProximity: floorProximity
        )
    }

    private static func percentile(_ values: [Float], _ p: Float) -> Float? {
        guard values.count >= 20 else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Float(sorted.count) * p))]
    }
}
