import Combine
import CoreImage
import UIKit

/// Mode lunettes : la vidéo des Ray-Ban Meta est affichée sur le téléphone,
/// l'IA l'analyse, et le même guidage que le mode iPhone parle et vibre.
final class GlassesEngine: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var frame: UIImage?
    @Published private(set) var distances: [Zone: Float] = [:]
    @Published private(set) var level: AlertLevel = .none
    @Published private(set) var lastMessage = ""

    let glasses = GlassesStream()
    private let depth = MonocularDepthEstimator()
    private let guidance = GuidanceController()
    private let recognizer = ObjectRecognizer()
    private let textReader = TextReader()
    private let floor = FloorAnalyzer()
    private let aiQueue = DispatchQueue(label: "visionguide.glasses.ai", qos: .userInitiated)
    private let ciContext = CIContext()
    private var cancellables: Set<AnyCancellable> = []

    // Fil principal uniquement.
    private var analyzing = false
    private var lastAnalysis = Date.distantPast
    private var lastOutput: MonocularDepthEstimator.Output?

    init() {
        glasses.onFrame = { [weak self] image in
            DispatchQueue.main.async { self?.handle(image) }
        }
        // Les changements des lunettes (état, statut) rafraîchissent l'écran.
        glasses.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        textReader.onText = { [weak self] result in
            guard let self = self, self.isRunning, self.guidance.readAloud(result) else { return false }
            self.lastMessage = result.text
            return true
        }
    }

    func start() {
        guard depth.isAvailable else {
            say(Language.current.modelError)
            return
        }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        glasses.start()
        say(Language.current.startGlasses)
    }

    func stop() {
        glasses.stop()
        guidance.reset()
        textReader.reset()
        floor.reset()
        isRunning = false
        distances = [:]
        level = .none
        UIApplication.shared.isIdleTimerDisabled = false
        say(Language.current.stopped)
    }

    /// Place-toi à 1 mètre d'un objet, vise-le avec le regard, puis appuie.
    func calibrate() {
        guard let output = lastOutput else {
            say(Language.current.startGlassesFirst)
            return
        }
        depth.calibrate(with: output)
        say(Language.current.calibrated)
    }

    private func say(_ text: String) {
        guidance.speech.say(text, interrupt: true)
        lastMessage = text
    }

    // MARK: - Analyse des images (environ 8 par seconde)

    private func handle(_ image: UIImage) {
        frame = image
        guard isRunning, !analyzing, Date().timeIntervalSince(lastAnalysis) >= 0.12,
              let cgImage = cgImage(from: image) else { return }
        analyzing = true
        lastAnalysis = Date()
        aiQueue.async { [weak self] in
            guard let self = self else { return }
            let output = self.depth.estimate(cgImage)
            DispatchQueue.main.async {
                self.analyzing = false
                guard self.isRunning, let output = output else { return }
                self.lastOutput = output
                self.floor.request(cgImage)
                let decision = self.guidance.decide(output.reading, stairs: nil, floor: self.floor.state)
                if decision.level != .none && decision.subject == .obstacle {
                    self.recognizer.requestRecognition(of: cgImage)
                }
                self.textReader.request(cgImage)
                // Un câble par terre passe avant « Libre » (le pied peut s'y prendre) ; un danger passe avant tout.
                if self.floor.state.cable, !self.textReader.seesText, decision.level < .danger, let spoken = self.guidance.warnCable() {
                    self.lastMessage = spoken
                }
                if let spoken = self.guidance.apply(decision, label: self.recognizer.currentLabel(), mute: self.textReader.seesText) {
                    self.lastMessage = spoken
                }
                self.distances = output.reading.distances
                self.level = decision.level
            }
        }
    }

    private func cgImage(from image: UIImage) -> CGImage? {
        if let cgImage = image.cgImage { return cgImage }
        if let ciImage = image.ciImage { return ciContext.createCGImage(ciImage, from: ciImage.extent) }
        return nil
    }
}
