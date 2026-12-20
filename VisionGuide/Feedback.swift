import AVFoundation
import CoreHaptics

/// Niveau d'alerte selon la distance.
enum AlertLevel: Int, Comparable {
    case none = 0, far, near, danger

    init(distance: Float) {
        switch distance {
        case ..<1.0: self = .danger
        case ..<2.0: self = .near
        case ..<3.0: self = .far
        default: self = .none
        }
    }

    static func < (a: AlertLevel, b: AlertLevel) -> Bool { a.rawValue < b.rawValue }
}

// MARK: - Voix

final class SpeechManager: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    /// Fin de la dernière phrase (dite en entier ou coupée).
    private var lastFinished = Date.distantPast
    /// La phrase en cours (isSpeaking d'iOS met un instant à passer à vrai).
    private var current: AVSpeechUtterance?
    private var startedAt = Date.distantPast

    override init() {
        super.init()
        synthesizer.delegate = self
        // .playback : la voix sort même si le téléphone est en mode silencieux.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    /// Vrai si rien n'est dit et que le silence dure depuis au moins `seconds`.
    func isQuiet(for seconds: TimeInterval) -> Bool {
        // Sécurité : si iOS n'a jamais signalé la fin, on ne reste pas muet pour toujours.
        if current != nil, !synthesizer.isSpeaking, Date().timeIntervalSince(startedAt) > 1.5 {
            current = nil
            lastFinished = Date()
        }
        return current == nil && !synthesizer.isSpeaking && Date().timeIntervalSince(lastFinished) >= seconds
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finished(utterance) }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finished(utterance) }
    }

    private func finished(_ utterance: AVSpeechUtterance) {
        lastFinished = Date()
        if current === utterance { current = nil }
    }

    /// Renvoie false si le message n'a pas été dit (une autre phrase est en cours).
    @discardableResult
    func say(_ text: String, interrupt: Bool = false, voice: AVSpeechSynthesisVoice? = nil) -> Bool {
        if current != nil || synthesizer.isSpeaking {
            guard interrupt else { return false }
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        let language = Language.current
        utterance.voice = voice ?? language.voice
        utterance.rate = voice == nil ? language.speechRate : 0.5
        current = utterance
        startedAt = Date()
        synthesizer.speak(utterance)
        return true
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        current = nil
    }
}

// MARK: - Vibrations

/// Plus l'obstacle est proche, plus les vibrations sont fortes et rapprochées.
final class HapticsManager {
    private var engine: CHHapticEngine?
    private var timer: Timer?
    private(set) var level: AlertLevel = .none

    init() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        engine = try? CHHapticEngine()
        engine?.playsHapticsOnly = true
        engine?.isAutoShutdownEnabled = false
        engine?.resetHandler = { [weak self] in try? self?.engine?.start() }
        try? engine?.start()
    }

    func setLevel(_ newLevel: AlertLevel) {
        guard newLevel != level else { return }
        level = newLevel
        timer?.invalidate()
        timer = nil
        let interval: TimeInterval
        switch newLevel {
        case .none: return
        case .far: interval = 0.9
        case .near: interval = 0.4
        case .danger: interval = 0.22
        }
        pulse()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.pulse()
        }
    }

    private func pulse() {
        guard let engine = engine else { return }
        let intensity: Float, sharpness: Float, duration: TimeInterval
        switch level {
        case .none: return
        case .far: (intensity, sharpness, duration) = (0.45, 0.3, 0)
        case .near: (intensity, sharpness, duration) = (0.75, 0.5, 0)
        case .danger: (intensity, sharpness, duration) = (1.0, 0.8, 0.2)  // quasi continu
        }
        let parameters = [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
        ]
        let event = duration > 0
            ? CHHapticEvent(eventType: .hapticContinuous, parameters: parameters, relativeTime: 0, duration: duration)
            : CHHapticEvent(eventType: .hapticTransient, parameters: parameters, relativeTime: 0)
        do {
            let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            try? engine.start()
        }
    }

    func stop() { setLevel(.none) }
}
