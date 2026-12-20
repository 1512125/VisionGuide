import AVFoundation
import Foundation

/// Langue des alertes (PRD : darija, arabe ou français). Gardée entre deux lancements.
enum Language: String, CaseIterable, Identifiable {
    case darija, arabic, french

    var id: String { rawValue }

    static var current: Language {
        get { Language(rawValue: UserDefaults.standard.string(forKey: "language") ?? "") ?? .darija }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "language") }
    }

    /// Nom affiché dans le sélecteur, écrit dans la langue elle-même.
    var name: String {
        switch self {
        case .darija: return "الدارجة"
        case .arabic: return "العربية"
        case .french: return "Français"
        }
    }

    /// Voix iOS. Il n'existe pas de voix darija : on lit la darija (écrite en arabe) avec la voix arabe.
    var voice: AVSpeechSynthesisVoice? {
        switch self {
        case .french: return AVSpeechSynthesisVoice(language: "fr-FR")
        case .darija, .arabic:
            return AVSpeechSynthesisVoice(language: "ar-SA") ?? AVSpeechSynthesisVoice(language: "ar-001")
        }
    }

    var speechRate: Float { self == .french ? 0.55 : 0.5 }
    var isRightToLeft: Bool { self != .french }

    private func pick(_ darija: String, _ arabic: String, _ french: String) -> String {
        switch self {
        case .darija: return darija
        case .arabic: return arabic
        case .french: return french
        }
    }

    // MARK: - Écran

    var tapToStart: String { pick("كليكي باش تبدا", "المس الشاشة للبدء", "Touche l'écran pour démarrer") }
    var tapToStop: String { pick("كليكي باش توقف", "المس الشاشة للإيقاف", "Touche l'écran pour arrêter") }
    var holdPhone: String {
        pick("شد التيليفون قدام صدرك", "أمسك الهاتف أمام صدرك", "Tiens le téléphone devant ta poitrine")
    }
    var free: String { pick("خاوي", "خالٍ", "libre") }
    var waitingGlasses: String { pick("كنتسناو الفيديو ديال النظارات", "في انتظار فيديو النظارات", "En attente de la vidéo des lunettes") }

    // MARK: - Messages du guidage
    // Darija : écrite comme on la parle au Maroc (« حبس »، « ليمن »، « مترو »), et très courte :
    // une alerte = 1 ou 2 mots, pour ne pas couvrir les bruits de la rue.

    var startPhone: String { pick("يالاه، بدينا.", "بدأنا.", "C'est parti.") }
    var startPhoneEstimate: String { pick("بدينا. تمشى بشوية.", "بدأنا. امش ببطء.", "C'est parti. Doucement.") }
    var startGlasses: String { pick("بدينا. شوف قدامك.", "بدأنا. انظر أمامك.", "C'est parti. Regarde devant.") }
    var stopped: String { pick("سالينا.", "انتهى.", "Terminé.") }
    /// Quand l'IA ne sait pas quoi dire : elle demande de balayer à gauche et à droite.
    var scan: String { pick("وريني ليسر وليمن.", "أرني اليسار واليمين.", "Montre-moi gauche, droite.") }
    var initializing: String { scan }
    var cameraError: String { pick("الكاميرا فيها مشكل.", "خطأ في الكاميرا.", "Erreur caméra.") }
    var modelError: String { pick("الذكاء الاصطناعي ما خدامش.", "النموذج لا يعمل.", "Modèle IA indisponible.") }
    var startGlassesFirst: String { pick("شعل النظارات بعدا.", "شغل النظارات أولا.", "Allume d'abord les lunettes.") }
    var calibrated: String { pick("سافي، سير.", "تمت المعايرة.", "Calibré.") }
    var pathClear: String { pick("الطريق خاوية.", "الطريق خالية.", "Libre.") }
    /// Marron devant (couleur des marches de la salle), sans mesure 3D.
    var stairsAhead: String { pick("دروج قدامك.", "درج أمامك.", "Escalier devant.") }
    var cable: String { pick("خيط فالأرض.", "سلك على الأرض.", "Câble au sol.") }
    var stop: String { pick("حبس!", "قف!", "Stop !") }

    func action(_ action: GuidanceAction) -> String {
        switch action {
        case .goLeft: return pick("ليسر.", "يسارا.", "Gauche.")
        case .goRight: return pick("ليمن.", "يمينا.", "Droite.")
        case .scan: return scan
        case .slowDown: return pick("بشوية.", "ببطء.", "Doucement.")
        case .stopAtEdge: return pick("عنداك.", "الحافة.", "Le bord.")
        case .liftFoot: return pick("هز رجلك.", "ارفع قدمك.", "Lève le pied.")
        case .walkSlowly: return pick("بشوية.", "ببطء.", "Doucement.")
        }
    }

    private var comma: String { self == .french ? "," : "،" }

    /// « Chaise, 2 mètres. » — tout près, la distance ne sert plus : « Stop ! Chaise. ».
    func obstacle(_ key: String?, at distance: Float, danger: Bool) -> String {
        // Une personne : toujours « Personne devant » (elle bouge, la distance change vite).
        if key == "person" { return pick("بنادم قدامك.", "شخص أمامك.", "Personne devant.") }
        let name = objectName(key, short: danger)
        if danger { return name.isEmpty ? "" : name.capitalizingFirst + "." }
        return "\(name.capitalizingFirst)\(comma) \(spokenDistance(distance))."
    }

    func stairs(down: Bool, single: Bool, at distance: Float, danger: Bool) -> String {
        let what: String
        switch (down, single) {
        case (false, true): what = pick("درجة طالعة", "درجة صاعدة", "Marche qui monte")
        case (false, false): what = pick("دروج طالعين", "درج صاعد", "Escalier qui monte")
        case (true, true): what = pick("درجة هابطة", "درجة نازلة", "Marche qui descend")
        case (true, false): what = pick("دروج هابطين", "درج نازل", "Escalier qui descend")
        }
        return danger ? what + "." : "\(what)\(comma) \(spokenDistance(distance))."
    }

    // MARK: - Distances

    /// 1,6 → « 1 mètre et demi » / « مترو ونص » / « متر ونصف ».
    func spokenDistance(_ d: Float) -> String {
        if d < 0.95 {
            let tens = min(9, max(1, Int((d * 10).rounded())))
            switch self {
            case .french: return "\(tens * 10) centimètres"
            case .darija: return tens == 5 ? "نص مترو" : Self.darijaTens[tens - 1] + " سونتي"
            case .arabic: return Self.arabicTens[tens - 1] + " سنتيمترا"
            }
        }
        let half = max(1, (d * 2).rounded() / 2)
        let meters = min(5, Int(half))
        let andHalf = half > Float(Int(half)) && Int(half) < 5
        switch self {
        case .french:
            let unit = meters > 1 ? "mètres" : "mètre"
            return andHalf ? "\(meters) \(unit) et demi" : "\(meters) \(unit)"
        case .darija:
            return Self.darijaMeters[meters - 1] + (andHalf ? " ونص" : "")
        case .arabic:
            return Self.arabicMeters[meters - 1] + (andHalf ? " ونصف" : "")
        }
    }

    private static let darijaTens = ["عشرة", "عشرين", "تلاتين", "ربعين", "خمسين", "ستين", "سبعين", "تمانين", "تسعين"]
    private static let arabicTens = ["عشرة", "عشرين", "ثلاثين", "أربعين", "خمسين", "ستين", "سبعين", "ثمانين", "تسعين"]
    private static let darijaMeters = ["مترو", "جوج مترو", "تلاتة مترو", "ربعة مترو", "خمسة مترو"]
    private static let arabicMeters = ["متر", "متران", "ثلاثة أمتار", "أربعة أمتار", "خمسة أمتار"]

    // MARK: - Objets reconnus par l'IA

    /// `short` : sans article en français (« chaise »), vide si l'objet est inconnu.
    func objectName(_ key: String?, short: Bool = false) -> String {
        guard let key = key, let names = Self.objectNames[key] else {
            return short ? "" : pick("شي حاجة", "عائق", "obstacle")
        }
        let name = pick(names.0, names.1, names.2)
        guard short || self == .french else { return name }
        // Le nom seul, sans « un / une / des ».
        if self == .french, let space = name.firstIndex(of: " ") {
            let article = name[..<space]
            if ["un", "une", "des"].contains(article) { return String(name[name.index(after: space)...]) }
        }
        return name
    }

    /// Clé → (darija, arabe, français).
    private static let objectNames: [String: (String, String, String)] = [
        "person": ("بنادم", "شخص", "une personne"),
        "chair": ("كرسي", "كرسي", "une chaise"),
        "table": ("طابلة", "طاولة", "une table"),
        "desk": ("بيرو", "مكتب", "un bureau"),
        "sofa": ("سداري", "أريكة", "un canapé"),
        "bench": ("بانكة", "مقعد", "un banc"),
        "bed": ("فراش", "سرير", "un lit"),
        "door": ("باب", "باب", "une porte"),
        "stairs": ("دروج", "درج", "des escaliers"),
        "car": ("طوموبيل", "سيارة", "une voiture"),
        "bus": ("طوبيس", "حافلة", "un bus"),
        "truck": ("كاميون", "شاحنة", "un camion"),
        "bicycle": ("بشكليط", "دراجة", "un vélo"),
        "motorcycle": ("موطور", "دراجة نارية", "une moto"),
        "tree": ("شجرة", "شجرة", "un arbre"),
        "plant": ("غراسة", "نبتة", "une plante"),
        "fence": ("باريير", "حاجز", "une barrière"),
        "pole": ("بوطو", "عمود", "un poteau"),
        "streetlight": ("بوطو", "عمود إنارة", "un lampadaire"),
        "trash": ("بركاصة", "سلة المهملات", "une poubelle"),
        "box": ("كارطونة", "صندوق", "un carton"),
        "furniture": ("مويبل", "خزانة", "un meuble"),
        "shelf": ("رف", "رف", "une étagère"),
        "refrigerator": ("فريجيدير", "ثلاجة", "un frigo"),
        "dog": ("كلب", "كلب", "un chien"),
        "cat": ("مشة", "قط", "un chat"),
        "stroller": ("كروسة", "عربة أطفال", "une poussette"),
    ]
}

extension String {
    var capitalizingFirst: String { prefix(1).uppercased() + dropFirst() }
}
