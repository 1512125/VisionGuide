import AVFoundation
import CoreVideo
import Foundation
import NaturalLanguage
import Vision

/// Lit les textes visés (boîte de médicament, panneau, document) dans la langue où ils sont écrits.
///
/// L'IA fait deux choses : Vision reconnaît les lettres dans le viseur (OCR, hors ligne),
/// puis NaturalLanguage devine la langue du texte pour choisir la bonne voix.
/// Un texte n'est lu que s'il remplit la plus grande partie de l'écran (sinon, on garde les obstacles),
/// s'il est vu deux fois de suite (pas de lecture de bruit),
/// et il n'est pas relu tant qu'il reste devant la caméra.
final class TextReader {
    struct Result {
        let text: String
        /// Voix de la langue du texte (arabe, français, anglais…).
        let voice: AVSpeechSynthesisVoice?
    }

    private let queue = DispatchQueue(label: "visionguide.text", qos: .utility)
    private var busy = false
    private var lastRun = Date.distantPast
    private var candidate = ""
    private var lastRead = ""
    /// Dernière fois que le texte déjà lu était encore visible.
    private var lastReadSeenAt = Date.distantPast
    private var lastTextAt = Date.distantPast

    /// Un texte est visé en ce moment : le guidage se tait pour le laisser lire. Fil principal.
    var seesText: Bool { Date().timeIntervalSince(lastTextAt) < 2 }

    /// Appelé sur le fil principal quand un nouveau texte doit être lu.
    /// Renvoie false s'il n'a pas pu être dit : il sera retenté.
    var onText: ((Result) -> Bool)?

    /// Image de l'iPhone (capteur en paysage, téléphone en portrait). Fil principal.
    func request(_ pixelBuffer: CVPixelBuffer) {
        run { VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right) }
    }

    /// Image des lunettes (déjà droite). Fil principal.
    func request(_ image: CGImage) {
        run { VNImageRequestHandler(cgImage: image, orientation: .up) }
    }

    func reset() {
        candidate = ""
        lastRead = ""
        lastReadSeenAt = .distantPast
        lastTextAt = .distantPast
    }

    private func run(_ makeHandler: @escaping () -> VNImageRequestHandler) {
        guard !busy, Date().timeIntervalSince(lastRun) > 0.5 else { return }
        busy = true
        lastRun = Date()
        queue.async { [weak self] in
            let found = Self.recognize(makeHandler())
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                self.consider(found)
            }
        }
    }

    private func consider(_ found: Found?) {
        guard let found = found else {
            candidate = ""
            return
        }
        let text = found.text
        let now = Date()
        // Le texte remplit l'écran : l'utilisateur veut le lire, le guidage se tait.
        lastTextAt = now
        // Le même texte, toujours devant : on ne le relit pas. Détourne puis revise (3 s) pour le relire.
        if Self.similar(text, lastRead) && now.timeIntervalSince(lastReadSeenAt) < 3 {
            lastReadSeenAt = now
            return
        }
        // Vu deux fois de suite (l'OCR varie un peu d'une image à l'autre).
        let stable = Self.similar(text, candidate)
        candidate = text
        guard stable else { return }
        guard onText?(Result(text: text, voice: Self.voice(for: text))) == true else { return }
        lastRead = text
        lastReadSeenAt = now
    }

    // MARK: - Reconnaissance (arrière-plan)

    /// Toute l'image : on mesure quelle part de l'écran le texte occupe.
    private static let region = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Le bloc de texte (du premier au dernier mot) doit couvrir au moins 35 % de l'écran,
    /// et les lettres elles-mêmes au moins 8 % : un document ou une boîte tenus devant la caméra,
    /// pas une affiche, une étiquette lointaine ou un écran au fond de la salle.
    private static let minBlockArea: Float = 0.35
    private static let minLettersArea: Float = 0.08

    private static func recognize(_ handler: VNImageRequestHandler) -> Found? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.regionOfInterest = region
        let wanted = ["ar-SA", "fr-FR", "en-US", "es-ES"]
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        request.recognitionLanguages = wanted.filter(supported.contains)
        request.automaticallyDetectsLanguage = true
        try? handler.perform([request])

        // De haut en bas, seulement les lignes sûres et assez grandes (pas les petits caractères flous).
        let kept = (request.results ?? [])
            .filter { $0.boundingBox.height > 0.015 }
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { observation -> (String, CGRect)? in
                guard let best = observation.topCandidates(1).first, best.confidence >= 0.5 else { return nil }
                let line = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                return line.filter(\.isLetter).count >= 2 ? (line, observation.boundingBox) : nil
            }
        let text = kept.map(\.0).joined(separator: ". ")
        guard text.filter(\.isLetter).count >= 4 else { return nil }
        // Part de l'écran occupée : le bloc entier, et les lignes elles-mêmes.
        let block = kept.dropFirst().reduce(kept[0].1) { $0.union($1.1) }
        let letters = kept.reduce(0) { $0 + $1.1.width * $1.1.height }
        guard Float(block.width * block.height) >= minBlockArea, Float(letters) >= minLettersArea else {
            return nil  // texte trop petit à l'écran : on l'ignore, le guidage continue
        }
        return Found(text: String(text.prefix(300)))
    }

    private struct Found {
        let text: String
    }

    // MARK: - Langue du texte

    private static func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.arabic, .french, .english, .spanish]
        recognizer.processString(text)
        // Des lettres arabes : on lit en arabe, même si le reste est en français.
        let code: String
        if text.unicodeScalars.contains(where: { (0x0600...0x06FF).contains($0.value) }) {
            code = "ar-SA"
        } else {
            switch recognizer.dominantLanguage {
            case .english?: code = "en-US"
            case .spanish?: code = "es-ES"
            default: code = "fr-FR"
            }
        }
        return AVSpeechSynthesisVoice(language: code) ?? AVSpeechSynthesisVoice(language: String(code.prefix(2)))
    }

    /// Même texte à peu près : au moins 60 % de mots en commun.
    private static func similar(_ a: String, _ b: String) -> Bool {
        let wa = words(a), wb = words(b)
        guard !wa.isEmpty, !wb.isEmpty else { return false }
        return Double(wa.intersection(wb).count) / Double(max(wa.count, wb.count)) >= 0.6
    }

    private static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }
}
