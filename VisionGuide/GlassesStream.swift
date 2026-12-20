import Foundation
import MWDATCamera
import MWDATCore
import UIKit

/// Connexion aux lunettes Ray-Ban Meta et réception du flux caméra en direct
/// (SDK Meta Wearables Device Access Toolkit).
///
/// Avant la première utilisation : appairer les lunettes dans l'app Meta AI
/// et y activer le Mode développeur.
final class GlassesStream: ObservableObject {
    @Published private(set) var status = "Lunettes non connectées"
    @Published private(set) var isRegistered = false
    @Published private(set) var isStreaming = false

    /// Appelé pour chaque image reçue, sur un fil quelconque.
    var onFrame: ((UIImage) -> Void)?

    private var session: DeviceSession?
    private var camera: Camera?
    private var tokens: [any AnyListenerToken] = []

    /// À appeler une fois, au lancement de l'app.
    static func configure() {
        do {
            try Wearables.configure()
        } catch {
            print("Configuration du SDK Meta impossible : \(error)")
        }
    }

    init() {
        updateRegistration(Wearables.shared.registrationState)
        Task { [weak self] in
            for await state in Wearables.shared.registrationStateStream() {
                self?.updateRegistration(state)
            }
        }
    }

    // MARK: - Inscription (ouvre l'app Meta AI)

    func register() {
        setStatus("Ouverture de l'app Meta AI…")
        Task {
            do {
                try await Wearables.shared.startRegistration()
            } catch {
                setStatus("Inscription impossible : \(error.localizedDescription)")
            }
        }
    }

    /// L'app Meta AI revient vers VisionGuide avec une adresse visionguide://…
    func handle(_ url: URL) {
        Task {
            do {
                _ = try await Wearables.shared.handleUrl(url)
            } catch {
                setStatus("Réponse de Meta AI invalide : \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Flux caméra

    func start() {
        guard session == nil else { return }
        Task { await startStream() }
    }

    private func startStream() async {
        do {
            setStatus("Autorisation de la caméra des lunettes…")
            var permission = try await Wearables.shared.checkPermissionStatus(.camera)
            if permission != .granted {
                permission = try await Wearables.shared.requestPermission(.camera)
            }
            guard permission == .granted else {
                setStatus("Caméra des lunettes refusée : autorise-la dans l'app Meta AI.")
                return
            }

            setStatus("Connexion aux lunettes…")
            let session = try Wearables.shared.createSession(
                deviceSelector: AutoDeviceSelector(wearables: Wearables.shared)
            )
            self.session = session
            tokens.append(session.errorPublisher.listen { [weak self] error in
                self?.setStatus("Lunettes : \(error.description)")
            })
            try session.start()
            guard await waitUntilStarted(session) else {
                setStatus("Les lunettes ne répondent pas. Vérifie qu'elles sont allumées et portées.")
                stop()
                return
            }

            // Basse résolution : suffisante pour l'IA et plus rapide à transmettre.
            let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
            guard let camera = try session.addCamera(config: config) else {
                setStatus("La caméra des lunettes n'est pas disponible.")
                stop()
                return
            }
            self.camera = camera
            let stream = camera.stream
            tokens.append(stream.statePublisher.listen { [weak self] state in
                self?.update(state)
            })
            tokens.append(stream.errorPublisher.listen { [weak self] error in
                self?.setStatus("Flux vidéo : \(error.description)")
            })
            tokens.append(stream.videoFramePublisher.listen { [weak self] frame in
                guard let self = self, let image = frame.makeUIImage() else { return }
                self.onFrame?(image)
            })
            stream.start()
        } catch {
            setStatus("Erreur lunettes : \(error.localizedDescription)")
            stop()
        }
    }

    func stop() {
        camera?.stream.stop()
        camera?.stop()
        session?.stop()
        camera = nil
        session = nil
        tokens.removeAll()
        DispatchQueue.main.async {
            self.isStreaming = false
            if self.status.hasPrefix("Flux") || self.status.hasPrefix("Vidéo") {
                self.status = "Flux arrêté"
            }
        }
    }

    /// La session démarre en arrière-plan : on attend qu'elle soit prête (15 s au plus).
    private func waitUntilStarted(_ session: DeviceSession) async -> Bool {
        for _ in 0..<150 {
            switch session.state {
            case .started: return true
            case .stopped: return false
            default: try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return false
    }

    private func update(_ state: StreamState) {
        let text: String
        switch state {
        case .waitingForDevice: text = "En attente des lunettes…"
        case .starting: text = "Démarrage de la vidéo…"
        case .streaming: text = "Vidéo des lunettes en direct"
        case .paused: text = "Vidéo en pause (lunettes retirées ?)"
        case .stopping, .stopped: text = "Vidéo arrêtée"
        }
        DispatchQueue.main.async {
            self.isStreaming = state == .streaming
            self.status = text
        }
    }

    private func updateRegistration(_ state: RegistrationState) {
        DispatchQueue.main.async {
            self.isRegistered = state == .registered
            switch state {
            case .registered: if !self.isStreaming { self.status = "Lunettes connectées" }
            case .registering: self.status = "Inscription en cours dans Meta AI…"
            case .available: self.status = "Lunettes non connectées"
            case .unavailable: self.status = "App Meta AI introuvable ou lunettes indisponibles"
            @unknown default: break
            }
        }
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { self.status = text }
    }
}
