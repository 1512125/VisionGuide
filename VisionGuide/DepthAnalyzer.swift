import ARKit
import simd

/// Les trois zones devant l'utilisateur, vues depuis l'écran tenu en portrait.
enum Zone: Int, CaseIterable {
    case left, center, right

    /// Comment la zone est dite à voix haute.
    var spoken: String {
        switch self {
        case .left: return "à gauche"
        case .center: return "devant toi"
        case .right: return "à droite"
        }
    }

    var title: String {
        switch self {
        case .left: return "Gauche"
        case .center: return "Viseur"
        case .right: return "Droite"
        }
    }

    /// La zone centrale est le viseur ; les côtés servent seulement à choisir où aller.
    static func at(u: Float) -> Zone {
        u < Aim.horizontal.lowerBound ? .left : (u <= Aim.horizontal.upperBound ? .center : .right)
    }
}

/// Le viseur : le rectangle au centre de l'image caméra, seul endroit dont on parle.
/// Coordonnées de l'image vue en portrait : 0…1, de gauche à droite et de haut en bas.
enum Aim {
    static let horizontal: ClosedRange<Float> = 0.35...0.65
    static let vertical: ClosedRange<Float> = 0.15...0.85
    /// Bande où l'on cherche les escaliers : un peu plus large, et sur toute la hauteur
    /// (le sol se voit dans le bas de l'image).
    static let stairsBand: ClosedRange<Float> = 0.3...0.7
}

// MARK: - Escaliers

enum StairsKind { case up, down }

struct StairsInfo {
    var kind: StairsKind
    /// Distance horizontale jusqu'à la première marche, en mètres.
    var distance: Float
    var steps: Int
}

/// Profil du sol devant l'utilisateur : la hauteur du sol, tranche par tranche de 20 cm.
/// Un escalier qui monte ou qui descend apparaît comme des paliers successifs.
struct GroundProfile {
    static let start: Float = 0.4
    static let binSize: Float = 0.2
    static let binCount = 20

    private var bins = [[Float]](repeating: [], count: binCount)
    private let origin: SIMD3<Float>
    private let forward: SIMD2<Float>

    init(cameraToWorld: simd_float4x4) {
        let c = cameraToWorld.columns
        origin = SIMD3(c.3.x, c.3.y, c.3.z)
        // La caméra regarde vers -z ; on garde la direction à plat (sans la pente du téléphone).
        let f = SIMD2(-c.2.x, -c.2.z)
        forward = simd_length(f) > 0.01 ? simd_normalize(f) : SIMD2(0, -1)
    }

    mutating func add(_ world: SIMD4<Float>) {
        let rel = SIMD3(world.x, world.y, world.z) - origin
        let ahead = rel.x * forward.x + rel.z * forward.y
        guard ahead >= Self.start else { return }
        let i = Int((ahead - Self.start) / Self.binSize)
        guard i < Self.binCount else { return }
        bins[i].append(rel.y)  // hauteur par rapport au téléphone
    }

    func detect(minCount: Int) -> StairsInfo? {
        var level: Float?
        var firstStep: Float?
        var up = 0, down = 0
        for (i, heights) in bins.enumerated() where heights.count >= minCount {
            // Le point le plus bas de la tranche, c'est le sol (un petit percentile contre le bruit).
            let sorted = heights.sorted()
            let ground = sorted[Int(Float(sorted.count - 1) * 0.1)]
            let distance = Self.start + Float(i) * Self.binSize
            guard let current = level else {
                // Premier sol vu : il doit être plausible (téléphone tenu entre 60 cm et 1,9 m du sol).
                guard ground < -0.6, ground > -1.9 else { return nil }
                level = ground
                continue
            }
            let diff = ground - current
            if abs(diff) < 0.06 {
                level = ground  // sol plat ou rampe douce : on suit
            } else if diff >= 0.1 && diff <= 0.3 {
                up += 1  // une contremarche (10 à 30 cm)
                level = ground
                firstStep = firstStep ?? distance
            } else if diff <= -0.1 {
                down += 1  // le sol disparaît vers le bas
                level = ground
                firstStep = firstStep ?? distance
            } else if diff > 0.3 {
                break  // meuble ou mur : ce n'est pas une marche
            }
        }
        guard let distance = firstStep else { return nil }
        if down > 0 && up == 0 { return StairsInfo(kind: .down, distance: distance, steps: down) }
        if up > 0 && down == 0 { return StairsInfo(kind: .up, distance: distance, steps: up) }
        return nil  // incohérent : sûrement du bruit
    }
}

/// N'annonce un escalier que s'il est vu dans au moins 4 des 6 dernières analyses.
struct StairsFilter {
    private var history: [StairsKind?] = []
    private var latest: [StairsKind: StairsInfo] = [:]

    mutating func update(_ info: StairsInfo?) -> StairsInfo? {
        history.append(info?.kind)
        if history.count > 6 { history.removeFirst() }
        if let info = info { latest[info.kind] = info }
        for kind in [StairsKind.down, .up] where history.filter({ $0 == kind }).count >= 4 {
            return latest[kind]
        }
        return nil
    }

    mutating func reset() {
        history = []
        latest = [:]
    }
}

enum DepthSource {
    case lidar, featurePoints, monocularAI

    var label: String {
        switch self {
        case .lidar: return "LiDAR : distances mesurées"
        case .featurePoints: return "Sans LiDAR : distances estimées"
        case .monocularAI: return "Lunettes : distances estimées par l'IA"
        }
    }
}

/// Distance de l'obstacle le plus proche dans chaque zone, en mètres (infini si rien).
struct DepthReading {
    var distances: [Zone: Float]
    var source: DepthSource
    var stairs: StairsInfo? = nil

    func distance(_ zone: Zone) -> Float { distances[zone] ?? .infinity }
}

/// Transforme la profondeur ARKit en distances par zone.
///
/// Chaque point mesuré est replacé en 3D dans le monde (ARKit connaît la gravité),
/// ce qui permet d'ignorer le sol et le plafond et de garder ce qui est
/// réellement sur le chemin, y compris les obstacles à hauteur de tête
/// que la canne blanche ne détecte pas.
struct DepthAnalyzer {
    /// Au-delà, on ignore.
    var maxRange: Float = 5.0
    /// Hauteur relative au téléphone (tenu à la poitrine) : en dessous, c'est le sol.
    var minHeight: Float = -1.0
    /// Au-dessus, c'est trop haut pour gêner (plafond).
    var maxHeight: Float = 0.7

    static var lidarAvailable: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    func analyze(_ frame: ARFrame) -> DepthReading {
        if let depth = frame.smoothedSceneDepth ?? frame.sceneDepth {
            return analyzeLiDAR(depth, frame: frame)
        }
        return analyzeFeaturePoints(frame)
    }

    // MARK: - LiDAR (iPhone Pro)

    private func analyzeLiDAR(_ depth: ARDepthData, frame: ARFrame) -> DepthReading {
        let map = depth.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let confidence = depth.confidenceMap
        if let confidence = confidence { CVPixelBufferLockBaseAddress(confidence, .readOnly) }
        defer { if let confidence = confidence { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) } }

        guard let base = CVPixelBufferGetBaseAddress(map) else {
            return DepthReading(distances: [:], source: .lidar)
        }
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let confBase = confidence.flatMap { CVPixelBufferGetBaseAddress($0) }
        let confRowBytes = confidence.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let minConfidence = UInt8(ARConfidenceLevel.medium.rawValue)

        // Les paramètres de la caméra sont donnés pour l'image couleur : on les ramène à la carte de profondeur.
        let imageSize = frame.camera.imageResolution
        let sx = Float(width) / Float(imageSize.width)
        let sy = Float(height) / Float(imageSize.height)
        let k = frame.camera.intrinsics
        let fx = k[0][0] * sx, fy = k[1][1] * sy
        let cx = k[2][0] * sx, cy = k[2][1] * sy
        let cameraToWorld = frame.camera.transform
        let phoneHeight = cameraToWorld.columns.3.y

        var samples: [Zone: [Float]] = [.left: [], .center: [], .right: []]
        var profile = GroundProfile(cameraToWorld: cameraToWorld)
        for y in stride(from: 0, to: height, by: 2) {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            let confRow = confBase?.advanced(by: y * confRowBytes).assumingMemoryBound(to: UInt8.self)
            // Image capteur en paysage, écran en portrait : une ligne de l'image = une colonne de l'écran,
            // une colonne de l'image = une ligne de l'écran.
            let u = 1 - (Float(y) + 0.5) / Float(height)
            let zone = Zone.at(u: u)
            let inStairsBand = Aim.stairsBand.contains(u)
            for x in stride(from: 0, to: width, by: 2) {
                if let confRow = confRow, confRow[x] < minConfidence { continue }
                let d = row[x]
                guard d > 0.15, d < maxRange else { continue }
                let local = SIMD4<Float>((Float(x) - cx) * d / fx, -(Float(y) - cy) * d / fy, -d, 1)
                let world = cameraToWorld * local
                if inStairsBand { profile.add(world) }
                let v = (Float(x) + 0.5) / Float(width)
                guard Aim.vertical.contains(v) else { continue }
                let relativeHeight = world.y - phoneHeight
                guard relativeHeight > minHeight, relativeHeight < maxHeight else { continue }
                samples[zone]!.append(d)
            }
        }
        return DepthReading(
            distances: samples.mapValues { robustMin($0, minCount: 30, percentile: 0.05) },
            source: .lidar,
            stairs: profile.detect(minCount: 12)
        )
    }

    // MARK: - Sans LiDAR (iPhone 17, Air…)

    /// Sans LiDAR, ARKit trouve quand même des points 3D en combinant caméra et capteurs de mouvement.
    /// Ils sont peu nombreux et absents sur les surfaces unies (mur blanc), d'où un mode « estimation ».
    private func analyzeFeaturePoints(_ frame: ARFrame) -> DepthReading {
        guard let points = frame.rawFeaturePoints?.points, !points.isEmpty else {
            return DepthReading(distances: [:], source: .featurePoints)
        }
        let cameraToWorld = frame.camera.transform
        let worldToCamera = cameraToWorld.inverse
        let phoneHeight = cameraToWorld.columns.3.y
        let k = frame.camera.intrinsics
        let imageWidth = Float(frame.camera.imageResolution.width)
        let imageHeight = Float(frame.camera.imageResolution.height)

        var samples: [Zone: [Float]] = [.left: [], .center: [], .right: []]
        var profile = GroundProfile(cameraToWorld: cameraToWorld)
        for point in points {
            let c = worldToCamera * SIMD4<Float>(point, 1)
            let d = -c.z
            guard d > 0.15, d < maxRange else { continue }
            let px = k[2][0] + k[0][0] * c.x / d
            let py = k[2][1] - k[1][1] * c.y / d
            guard px >= 0, px < imageWidth, py >= 0, py < imageHeight else { continue }
            let u = 1 - py / imageHeight
            let v = px / imageWidth
            if Aim.stairsBand.contains(u) { profile.add(SIMD4<Float>(point, 1)) }
            guard Aim.vertical.contains(v) else { continue }
            let relativeHeight = point.y - phoneHeight
            guard relativeHeight > minHeight, relativeHeight < maxHeight else { continue }
            samples[Zone.at(u: u)]!.append(d)
        }
        return DepthReading(
            distances: samples.mapValues { robustMin($0, minCount: 3, percentile: 0.1) },
            source: .featurePoints,
            stairs: profile.detect(minCount: 3)
        )
    }

    /// Le minimum ignorerait mal le bruit : on prend un petit percentile.
    private func robustMin(_ values: [Float], minCount: Int, percentile: Float) -> Float {
        guard values.count >= minCount else { return .infinity }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Float(sorted.count) * percentile))]
    }
}
