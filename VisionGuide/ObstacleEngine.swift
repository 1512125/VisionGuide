import ARKit
import Combine
import RealityKit
import UIKit

/// Relie tout : caméra et profondeur (ARKit) → analyse → décision → voix et vibrations.
final class ObstacleEngine: NSObject, ObservableObject, ARSessionDelegate {
    @Published private(set) var isRunning = false
    @Published private(set) var distances: [Zone: Float] = [:]
    @Published private(set) var level: AlertLevel = .none
    @Published private(set) var lastMessage = ""

    let source: DepthSource = DepthAnalyzer.lidarAvailable ? .lidar : .featurePoints
    /// Affiche la caméra (utile pour la démo devant le jury).
    let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)

    private let analyzer = DepthAnalyzer()
    private let guidance = GuidanceController()
    private let recognizer = ObjectRecognizer()
    private let textReader = TextReader()
    private let floor = FloorAnalyzer()
    private var stairsFilter = StairsFilter()
    private var lastProcessed: TimeInterval = 0
    private var announcedLimitedTracking = false

    override init() {
        super.init()
        arView.session.delegate = self
        textReader.onText = { [weak self] result in
            guard let self = self, self.isRunning, self.guidance.readAloud(result) else { return false }
            self.lastMessage = result.text
            return true
        }
    }

    func start() {
        let configuration = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            configuration.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
        arView.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        announcedLimitedTracking = false
        UIApplication.shared.isIdleTimerDisabled = true
        say(source == .lidar ? Language.current.startPhone : Language.current.startPhoneEstimate)
    }

    func stop() {
        arView.session.pause()
        guidance.reset()
        textReader.reset()
        floor.reset()
        stairsFilter.reset()
        isRunning = false
        distances = [:]
        level = .none
        UIApplication.shared.isIdleTimerDisabled = false
        say(Language.current.stopped)
    }

    private func say(_ text: String) {
        guidance.speech.say(text, interrupt: true)
        lastMessage = text
    }

    // MARK: - ARSessionDelegate (fil principal)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isRunning, frame.timestamp - lastProcessed >= 0.1 else { return }  // 10 analyses par seconde
        lastProcessed = frame.timestamp

        guard case .normal = frame.camera.trackingState else {
            guidance.haptics.stop()
            if !announcedLimitedTracking {
                announcedLimitedTracking = true
                say(Language.current.initializing)
            }
            return
        }

        let reading = analyzer.analyze(frame)
        let stairs = stairsFilter.update(reading.stairs)
        floor.request(frame.capturedImage)
        let decision = guidance.decide(reading, stairs: stairs, floor: floor.state)
        if decision.level != .none && decision.subject == .obstacle {
            recognizer.requestRecognition(of: frame.capturedImage)
        }
        textReader.request(frame.capturedImage)
        // Un câble par terre passe avant « Libre » (le pied peut s'y prendre) ; un danger passe avant tout.
        if floor.state.cable, !textReader.seesText, decision.level < .danger, let spoken = guidance.warnCable() {
            lastMessage = spoken
        }
        if let spoken = guidance.apply(decision, label: recognizer.currentLabel(), mute: textReader.seesText) {
            lastMessage = spoken
        }
        distances = reading.distances
        level = decision.level
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guidance.reset()
        isRunning = false
        say(Language.current.cameraError)
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guidance.haptics.stop()
    }
}
