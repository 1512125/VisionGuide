import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Regarde le sol devant les pieds (le bas de l'image) :
/// - sa couleur : gris = sol normal (pas de marche), marron = marches (salle du hackathon) ;
/// - un câble par terre (chargeur…), où le pied peut se prendre.
///
/// Deux IA travaillent ensemble : une analyse de couleur rapide (10 fois par seconde)
/// et le classifieur d'images d'Apple, limité au sol, qui reconnaît les cordons (1 fois par seconde).
final class FloorAnalyzer {
    /// Ce que montre le sol, lissé sur les dernières analyses. Fil principal.
    struct State {
        /// Le sol est gris : il n'y a pas de marche, même si la mesure 3D hésite.
        var isGray = false
        /// Du marron devant : des marches.
        var isBrown = false
        /// Un câble par terre.
        var cable = false
    }

    private(set) var state = State()

    // Réglages de la salle : couleurs en YCbCr (Cb : bleu ↔ jaune, Cr : vert ↔ rouge, 128 = neutre).
    private let grayChroma: Float = 12       // |Cb-128| et |Cr-128| sous ce seuil : gris
    private let brownFractionNeeded: Float = 0.2
    private let grayFractionNeeded: Float = 0.6

    /// Le sol dans l'image vue en portrait : bas de l'image, au centre (0…1, haut → bas).
    private let floorU: ClosedRange<Float> = 0.25...0.75
    private let floorV: ClosedRange<Float> = 0.62...0.97

    private let queue = DispatchQueue(label: "visionguide.floor", qos: .userInitiated)
    private var busy = false
    private var lastRun = Date.distantPast
    private var lastClassify = Date.distantPast
    private var colorHistory: [(gray: Bool, brown: Bool, thinWhite: Bool)] = []
    private var cordHistory: [Bool] = []

    /// Image de l'iPhone (YCbCr, capteur en paysage). Fil principal.
    func request(_ pixelBuffer: CVPixelBuffer) {
        run(classifyWith: { VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right) }) { [self] in
            stats(pixelBuffer)
        }
    }

    /// Image des lunettes (RGB, déjà droite). Fil principal.
    func request(_ image: CGImage) {
        run(classifyWith: { VNImageRequestHandler(cgImage: image, orientation: .up) }) { [self] in
            stats(image)
        }
    }

    func reset() {
        state = State()
        colorHistory = []
        cordHistory = []
    }

    private func run(classifyWith makeHandler: @escaping () -> VNImageRequestHandler,
                     colors: @escaping () -> ColorStats?) {
        guard !busy, Date().timeIntervalSince(lastRun) >= 0.1 else { return }
        busy = true
        lastRun = Date()
        let classify = Date().timeIntervalSince(lastClassify) >= 1
        if classify { lastClassify = Date() }
        queue.async { [weak self] in
            guard let self = self else { return }
            let stats = colors()
            let cord: Bool? = classify ? Self.seesCord(makeHandler()) : nil
            DispatchQueue.main.async {
                self.busy = false
                self.update(stats, cord: cord)
            }
        }
    }

    private func update(_ stats: ColorStats?, cord: Bool?) {
        if let stats = stats {
            colorHistory.append((stats.gray >= grayFractionNeeded && stats.brown < 0.08,
                                 stats.brown >= brownFractionNeeded,
                                 stats.thinWhite >= 0.006 && stats.thinWhite <= 0.15 && stats.gray >= 0.4))
            if colorHistory.count > 6 { colorHistory.removeFirst() }
        }
        if let cord = cord {
            cordHistory.append(cord)
            if cordHistory.count > 3 { cordHistory.removeFirst() }
        }
        // Une couleur doit être vue 4 fois sur les 6 dernières analyses (pas de clignotement).
        state.isGray = colorHistory.filter(\.gray).count >= 4
        state.isBrown = colorHistory.filter(\.brown).count >= 4
        // Câble : le classifieur voit un cordon 2 fois sur 3, ou une ligne blanche fine reste sur le sol gris.
        let cordSeen = cordHistory.filter { $0 }.count >= 2
        let whiteLine = colorHistory.filter(\.thinWhite).count >= 5
        state.cable = cordSeen || whiteLine
    }

    // MARK: - Classifieur d'Apple, limité au sol

    private static func seesCord(_ handler: VNImageRequestHandler) -> Bool {
        let request = VNClassifyImageRequest()
        // Vision : origine en bas à gauche. Le sol = bas de l'image.
        request.regionOfInterest = CGRect(x: 0.2, y: 0.02, width: 0.6, height: 0.38)
        try? handler.perform([request])
        return (request.results ?? []).contains {
            ($0.identifier == "cord" || $0.identifier == "rope") && $0.confidence > 0.2
        }
    }

    // MARK: - Couleurs

    struct ColorStats {
        var gray: Float
        var brown: Float
        /// Pixels blancs et fins (un câble blanc sur le sol), en proportion du sol.
        var thinWhite: Float
    }

    private let gridW = 40, gridH = 36

    /// Échantillonne le sol sur une grille et classe chaque point.
    private func classify(sample: (Float, Float) -> (y: Float, cb: Float, cr: Float)) -> ColorStats {
        var bright = [[Bool]](repeating: [Bool](repeating: false, count: gridW), count: gridH)
        var gray = 0, brown = 0
        for j in 0..<gridH {
            let v = floorV.lowerBound + (floorV.upperBound - floorV.lowerBound) * (Float(j) + 0.5) / Float(gridH)
            for i in 0..<gridW {
                let u = floorU.lowerBound + (floorU.upperBound - floorU.lowerBound) * (Float(i) + 0.5) / Float(gridW)
                let p = sample(u, v)
                let neutral = abs(p.cb - 128) < grayChroma && abs(p.cr - 128) < grayChroma
                if neutral && p.y > 200 { bright[j][i] = true }
                if neutral && p.y >= 35 && p.y <= 200 { gray += 1 }
                // Marron : rouge-orangé (Cr haut, Cb bas), ni trop sombre ni trop clair.
                if p.cr > 134 && p.cb < 124 && p.cr - 128 > (128 - p.cb) * 0.6 && p.y >= 30 && p.y <= 175 {
                    brown += 1
                }
            }
        }
        // Un câble est fin : blanc, mais pas ses voisins de part et d'autre (dans un sens ou l'autre).
        var thin = 0
        for j in 2..<(gridH - 2) {
            for i in 2..<(gridW - 2) where bright[j][i] {
                let acrossH = !bright[j][i - 2] && !bright[j][i + 2]
                let acrossV = !bright[j - 2][i] && !bright[j + 2][i]
                if acrossH || acrossV { thin += 1 }
            }
        }
        let total = Float(gridW * gridH)
        return ColorStats(gray: Float(gray) / total, brown: Float(brown) / total, thinWhite: Float(thin) / total)
    }

    /// iPhone : YCbCr 4:2:0 ; ligne de l'image = colonne de l'écran en portrait.
    private func stats(_ buffer: CVPixelBuffer) -> ColorStats? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
        let cPtr = cBase.assumingMemoryBound(to: UInt8.self)
        return classify { u, v in
            // Portrait (u gauche→droite, v haut→bas) → capteur : x = v·largeur, y = (1−u)·hauteur.
            let x = min(w - 1, max(0, Int(v * Float(w))))
            let y = min(h - 1, max(0, Int((1 - u) * Float(h))))
            let luma = Float(yPtr[y * yRow + x])
            let c = (y / 2) * cRow + (x / 2) * 2
            return (luma, Float(cPtr[c]), Float(cPtr[c + 1]))
        }
    }

    /// Lunettes : image RGB réduite, déjà droite.
    private func stats(_ image: CGImage) -> ColorStats? {
        let w = 90, h = 160
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return classify { u, v in
            let x = min(w - 1, max(0, Int(u * Float(w))))
            let y = min(h - 1, max(0, Int(v * Float(h))))  // la mémoire commence par le haut de l'image
            let o = (y * w + x) * 4
            let r = Float(pixels[o]), g = Float(pixels[o + 1]), b = Float(pixels[o + 2])
            return (0.299 * r + 0.587 * g + 0.114 * b,
                    128 - 0.1687 * r - 0.3313 * g + 0.5 * b,
                    128 + 0.5 * r - 0.4187 * g - 0.0813 * b)
        }
    }
}
