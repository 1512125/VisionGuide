import CoreVideo
import Foundation
import Vision

/// Dit ce qu'est l'obstacle (personne, chaise, porte…), avec les modèles intégrés à iOS, hors ligne.
/// Pour le prototype, pas de modèle à télécharger ; on pourra ajouter un modèle YOLO plus tard.
final class ObjectRecognizer {
    private let queue = DispatchQueue(label: "visionguide.recognizer", qos: .userInitiated)
    private var busy = false
    private var lastRun = Date.distantPast
    private var label: String?
    private var labelDate = Date.distantPast

    /// Nom de l'objet dans le viseur, s'il a été reconnu récemment. Fil principal.
    func currentLabel() -> String? {
        guard Date().timeIntervalSince(labelDate) < 2.5 else { return nil }
        return label
    }

    /// Lance une reconnaissance en arrière-plan, au plus une à la fois. Fil principal.
    /// Image de l'iPhone : capteur en paysage, téléphone en portrait (.right).
    func requestRecognition(of pixelBuffer: CVPixelBuffer) {
        run { VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right) }
    }

    /// Image des lunettes : déjà droite.
    func requestRecognition(of image: CGImage) {
        run { VNImageRequestHandler(cgImage: image, orientation: .up) }
    }

    private func run(_ makeHandler: @escaping () -> VNImageRequestHandler) {
        guard !busy, Date().timeIntervalSince(lastRun) > 0.8 else { return }
        busy = true
        lastRun = Date()
        queue.async { [weak self] in
            let result = Self.recognize(makeHandler())
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                self.label = result
                self.labelDate = Date()
            }
        }
    }

    /// Le viseur en coordonnées Vision (origine en bas à gauche ; il est symétrique, donc identique).
    private static let aimRect = CGRect(
        x: CGFloat(Aim.horizontal.lowerBound), y: CGFloat(1 - Aim.vertical.upperBound),
        width: CGFloat(Aim.horizontal.upperBound - Aim.horizontal.lowerBound),
        height: CGFloat(Aim.vertical.upperBound - Aim.vertical.lowerBound)
    )
    /// Le cœur du viseur : une personne n'est annoncée que si elle le touche.
    private static let aimCore = CGRect(x: 0.42, y: 0.3, width: 0.16, height: 0.4)

    private static func recognize(_ handler: VNImageRequestHandler) -> String? {
        let people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        let classify = VNClassifyImageRequest()
        classify.regionOfInterest = aimRect
        try? handler.perform([people, classify])

        if let humans = people.results,
           humans.contains(where: { $0.confidence > 0.5 && $0.boundingBox.intersects(aimCore) }) {
            return "person"
        }
        for observation in (classify.results ?? []).prefix(20) where observation.confidence > 0.3 {
            if let key = objectKeys[observation.identifier] { return key }
        }
        return nil
    }

    /// Identifiants du classifieur d'Apple → clé de l'objet (le nom dit dépend de la langue, voir Language).
    /// Seuls les objets qui peuvent bloquer le passage sont gardés.
    private static let objectKeys: [String: String] = [
        "chair": "chair", "table": "table", "desk": "desk",
        "sofa": "sofa", "couch": "sofa", "bench": "bench", "bed": "bed",
        // Pas d'« escalier » ici : le classifieur d'images le voit partout (chaises, tissus…).
        // Les escaliers ne sont annoncés que par la mesure 3D du LiDAR (DepthAnalyzer).
        "door": "door",
        "car": "car", "bus": "bus", "truck": "truck", "vehicle": "car",
        "bicycle": "bicycle", "motorcycle": "motorcycle", "scooter": "motorcycle",
        "tree": "tree", "plant": "plant", "houseplant": "plant",
        "fence": "fence", "pole": "pole", "streetlight": "streetlight",
        "trash_can": "trash", "garbage_can": "trash",
        "box": "box", "cardboard_box": "box", "furniture": "furniture",
        "cabinet": "furniture", "shelf": "shelf", "refrigerator": "refrigerator",
        "dog": "dog", "cat": "cat", "stroller": "stroller",
    ]
}
