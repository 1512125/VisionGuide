import Foundation

/// Ce qui est annoncé : un obstacle dans le viseur, ou un escalier.
enum Subject: Equatable {
    case obstacle, stairsUp, stairsDown
    /// Du marron devant (couleur des marches), direction inconnue.
    case stairsAhead
    /// L'IA n'a pas de mesure : elle demande de balayer à gauche et à droite.
    case unknown
}

/// Consigne d'action, dite dans la langue choisie.
enum GuidanceAction {
    /// Bloqué devant et pas de côté plus libre : « montre-moi gauche, droite ».
    case goLeft, goRight, scan, slowDown, stopAtEdge, liftFoot, walkSlowly
}

/// Ce que l'app a décidé pour l'instant présent.
struct GuidanceDecision {
    var level: AlertLevel
    var subject: Subject
    var distance: Float
    /// Une seule marche (sinon un escalier).
    var singleStep = false
    /// Consigne à donner : « Va à droite. », « Ralentis. »…
    var action: GuidanceAction?
}

/// Décide quoi faire, puis le dit et le fait vibrer.
///
/// Règles pour ne pas noyer l'utilisateur :
/// - on ne parle que de ce qui est dans le viseur (le centre de l'écran) ;
/// - une seule phrase à la fois, jamais coupée sauf pour un vrai danger ;
/// - un silence d'au moins 1,2 s entre deux phrases, et 2,5 s entre deux débuts ;
/// - une situation doit durer 0,3 s avant d'être annoncée (pas de clignotement).
final class GuidanceController {
    let speech = SpeechManager()
    let haptics = HapticsManager()

    private var lastLevel: AlertLevel = .none
    private var lastSpokenAt = Date.distantPast
    private var lastSpokenKey = ""
    /// Niveau annoncé le plus haut depuis le dernier « Passage libre ».
    private var announcedLevel: AlertLevel = .none
    private var candidateKey = ""
    private var candidateFrames = 0
    /// Niveau de la dernière phrase dite (après un « Stop », on attend 2 s).
    private var lastSpokenLevel: AlertLevel = .none
    private var unknownSince = Date.distantPast
    private var lastScanAt = Date.distantPast

    /// `floor` : la couleur du sol. Gris = pas de marche ; marron = marches.
    func decide(_ reading: DepthReading, stairs measured: StairsInfo?,
                floor: FloorAnalyzer.State = .init()) -> GuidanceDecision {
        // Sol tout gris : ce n'est pas une marche, même si la mesure 3D a cru en voir une.
        let stairs = floor.isGray ? nil : measured
        // Pas de mesure du tout (trop près, trop sombre, caméra cachée) : l'IA ne sait pas.
        if reading.distances.isEmpty && stairs == nil {
            return GuidanceDecision(level: .none, subject: .unknown, distance: .infinity)
        }
        let center = reading.distance(.center)
        let left = reading.distance(.left)
        let right = reading.distance(.right)

        // Hystérésis : pour baisser d'un niveau, il faut s'éloigner de 25 cm de plus.
        var centerLevel = AlertLevel(distance: center)
        if centerLevel < lastLevel {
            centerLevel = max(centerLevel, min(AlertLevel(distance: center - 0.25), lastLevel))
        }

        // Escalier : prioritaire, sauf si un obstacle est nettement plus urgent.
        if let stairs = stairs {
            let down = stairs.kind == .down
            // Un escalier qui descend est plus dangereux : on prévient 50 cm plus tôt.
            let stairsLevel = max(.far, AlertLevel(distance: stairs.distance - (down ? 0.5 : 0)))
            if stairsLevel >= centerLevel || !down {
                let action: GuidanceAction
                if stairsLevel == .danger {
                    action = down ? .stopAtEdge : .liftFoot
                } else {
                    action = .walkSlowly
                }
                return GuidanceDecision(
                    level: stairsLevel, subject: down ? .stairsDown : .stairsUp,
                    distance: stairs.distance, singleStep: stairs.steps == 1, action: action
                )
            }
        }

        // Marron sur le sol devant : les marches de la salle, même sans mesure 3D (lunettes).
        if stairs == nil && floor.isBrown && centerLevel < .danger {
            return GuidanceDecision(level: .near, subject: .stairsAhead, distance: center, action: .walkSlowly)
        }

        guard centerLevel >= .near else {
            return GuidanceDecision(level: centerLevel, subject: .obstacle, distance: center)
        }
        // Le viseur est bloqué : on regarde de quel côté c'est le plus dégagé.
        let bestSide: Zone = left >= right ? .left : .right
        let bestDistance = max(left, right)
        let action: GuidanceAction
        if bestDistance > max(center + 0.5, 1.5) {
            action = bestSide == .left ? .goLeft : .goRight
        } else {
            action = centerLevel == .danger ? .scan : .slowDown
        }
        return GuidanceDecision(level: centerLevel, subject: .obstacle, distance: center, action: action)
    }

    /// Applique la décision. Renvoie la phrase dite, s'il y en a une.
    @discardableResult
    /// `mute` : un texte est visé, on laisse la place à sa lecture (les vibrations continuent).
    func apply(_ decision: GuidanceDecision, label: String?, mute: Bool = false) -> String? {
        haptics.setLevel(decision.level)
        defer { lastLevel = decision.level }
        let now = Date()
        if mute {
            candidateKey = ""
            candidateFrames = 0
            return nil
        }

        // La situation doit être stable 3 analyses de suite (0,3 s).
        let key = decision.subject == .unknown ? "unknown"
            : decision.level == .none ? "none" : "\(decision.subject)-\(decision.level.rawValue)"
        if key == candidateKey {
            candidateFrames += 1
        } else {
            candidateKey = key
            candidateFrames = 1
        }
        if decision.subject == .unknown {
            if candidateFrames == 1 { unknownSince = now }
        }
        guard candidateFrames >= 3 else { return nil }

        // Une seule phrase à la fois : rien n'est envoyé tant que la phrase n'est pas finie.
        // Après un « Stop », 2 s de silence pour ne pas crier ; sinon un court souffle.
        // La décision est prise à ce moment-là, avec ce que la caméra voit maintenant.
        let pause: TimeInterval = lastSpokenLevel == .danger ? 2 : 0.6
        guard speech.isQuiet(for: pause) else { return nil }

        // L'IA ne voit rien depuis 2 s : elle demande de balayer, au plus toutes les 8 s.
        if decision.subject == .unknown {
            guard now.timeIntervalSince(unknownSince) > 2,
                  now.timeIntervalSince(lastScanAt) > 8 else { return nil }
            lastScanAt = now
            return say(Language.current.scan, at: now, key: key, level: .none)
        }

        // Plus rien dans le viseur : « Libre » tout de suite après un obstacle,
        // puis toutes les 5 s tant que c'est libre (l'utilisateur sait que l'app tourne).
        if decision.level == .none {
            announcedLevel = .none
            // Un câble vient d'être signalé : on ne dit pas « Libre » juste après.
            guard now.timeIntervalSince(lastCableAt) > 10 else { return nil }
            let justCleared = lastSpokenKey != "none"
            guard justCleared || now.timeIntervalSince(lastSpokenAt) >= 5 else { return nil }
            return say(Language.current.pathClear, at: now, key: "none", level: .none)
        }

        let sinceLast = now.timeIntervalSince(lastSpokenAt)
        let subjectChanged = !lastSpokenKey.hasPrefix("\(decision.subject)-")
        let escalated = decision.level > announcedLevel
        let repeatAfter: TimeInterval
        switch decision.level {
        case .danger: repeatAfter = 4
        case .near: repeatAfter = 7
        default: repeatAfter = .infinity  // loin : annoncé une seule fois
        }
        // On ne réannonce pas quand ça s'éloigne : seulement si ça se rapproche,
        // si ce n'est plus la même chose, ou pour rappeler un danger qui dure.
        guard escalated || subjectChanged || sinceLast > repeatAfter else { return nil }

        let text = phrase(for: decision, label: label)
        guard let spoken = say(text, at: now, key: key, level: decision.level) else { return nil }
        announcedLevel = max(announcedLevel, decision.level)
        if decision.action == .scan { lastScanAt = now }
        return spoken
    }

    /// `label` : la clé de l'objet reconnu par l'IA (« chair », « person »…).
    /// Très court : « Chaise, 2 mètres. » · « Stop ! Chaise. Droite. »
    private func phrase(for decision: GuidanceDecision, label: String?) -> String {
        let language = Language.current
        let danger = decision.level == .danger
        var parts: [String] = danger ? [language.stop] : []
        switch decision.subject {
        case .obstacle:
            parts.append(language.obstacle(label, at: decision.distance, danger: danger))
        case .stairsUp, .stairsDown:
            parts.append(language.stairs(down: decision.subject == .stairsDown,
                                         single: decision.singleStep, at: decision.distance, danger: danger))
        case .stairsAhead:
            parts.append(language.stairsAhead)
        case .unknown:
            break
        }
        if let action = decision.action { parts.append(language.action(action)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private var lastCableAt = Date.distantPast

    /// « Câble au sol », quand rien d'autre n'est dit, au plus toutes les 10 s.
    func warnCable() -> String? {
        let now = Date()
        let pause: TimeInterval = lastSpokenLevel == .danger ? 2 : 0.6
        guard now.timeIntervalSince(lastCableAt) > 10, speech.isQuiet(for: pause) else { return nil }
        lastCableAt = now
        return say(Language.current.cable, at: now, key: "cable", level: .near)
    }

    /// Lit un texte vu par l'IA, avec la voix de sa langue, seulement quand rien d'autre n'est dit.
    func readAloud(_ result: TextReader.Result) -> Bool {
        // Lire est voulu (l'utilisateur vise le texte) : on attend seulement la fin de la phrase en cours.
        guard speech.isQuiet(for: 0.3), speech.say(result.text, voice: result.voice) else { return false }
        lastSpokenAt = Date()
        lastSpokenLevel = .none
        return true
    }

    private func say(_ text: String, at now: Date, key: String, level: AlertLevel) -> String? {
        guard speech.say(text) else { return nil }
        lastSpokenAt = now
        lastSpokenKey = key
        lastSpokenLevel = level
        return text
    }

    func reset() {
        haptics.stop()
        lastLevel = .none
        lastSpokenKey = ""
        lastSpokenLevel = .none
        announcedLevel = .none
        candidateKey = ""
        candidateFrames = 0
        lastScanAt = .distantPast
    }

    static func spokenDistance(_ d: Float) -> String { Language.current.spokenDistance(d) }
}
