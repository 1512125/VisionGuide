import RealityKit
import SwiftUI

/// D'où viennent les images : la caméra de l'iPhone ou celle des lunettes.
enum CameraMode: String, CaseIterable {
    case iphone = "iPhone"
    case glasses = "Lunettes"
}

/// L'écran unique (PRD) : tout l'écran est un seul bouton Démarrer / Arrêter.
/// La couleur de fond, la voix et les vibrations disent le danger ; le texte est pour la démo
/// et pour l'accompagnateur. Les réglages (langue, caméra, lunettes) sont dans un menu à part.
struct ContentView: View {
    @StateObject private var engine = ObstacleEngine()
    @StateObject private var glassesEngine = GlassesEngine()
    @State private var mode: CameraMode = .iphone
    @State private var language = Language.current
    @State private var showSettings = false

    private var isRunning: Bool { mode == .iphone ? engine.isRunning : glassesEngine.isRunning }
    private var level: AlertLevel { mode == .iphone ? engine.level : glassesEngine.level }
    private var distances: [Zone: Float] { mode == .iphone ? engine.distances : glassesEngine.distances }
    private var lastMessage: String { mode == .iphone ? engine.lastMessage : glassesEngine.lastMessage }

    var body: some View {
        ZStack {
            // L'image : caméra de l'iPhone, ou vidéo des lunettes « projetée » sur l'écran.
            Group {
                if mode == .iphone {
                    ARViewContainer(arView: engine.arView)
                } else {
                    GlassesVideoView(frame: glassesEngine.frame, waiting: language.waitingGlasses)
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)

            // Le danger se voit de loin : tout l'écran prend la couleur de l'alerte.
            (isRunning ? level.color.opacity(level == .none ? 0.15 : 0.45) : Color.black.opacity(0.8))
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.25), value: level)
                .accessibilityHidden(true)

            if isRunning {
                AimOverlay(imageAspect: mode == .iphone ? 0.75 : 9.0 / 16.0)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }

            // Un seul geste : toucher n'importe où.
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture { toggle() }
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(isRunning ? language.tapToStop : language.tapToStart)
                .accessibilityHint(language.holdPhone)
                .accessibilityAction { toggle() }

            VStack(spacing: 16) {
                topBar
                Spacer()
                if isRunning { runningPanel } else { idlePanel }
                Spacer()
                if isRunning {
                    HStack(spacing: 8) {
                        ForEach(Zone.allCases, id: \.self) { zone in
                            ZoneTile(title: zoneTitle(zone), free: language.free,
                                     distance: distances[zone] ?? .infinity)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                Text(isRunning ? language.tapToStop : language.tapToStart)
                    .font(.title3.bold())
                    .foregroundStyle(.white.opacity(0.85))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding()
        }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .onChange(of: language) { _, newValue in Language.current = newValue }
        .onOpenURL { url in glassesEngine.glasses.handle(url) }
    }

    // MARK: - Morceaux de l'écran

    /// Choix de la langue (gros boutons, à l'arrêt seulement) et réglages de l'accompagnateur.
    private var topBar: some View {
        HStack(spacing: 8) {
            if !isRunning {
                ForEach(Language.allCases) { lang in
                    Button { language = lang } label: {
                        Text(lang.name)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .foregroundStyle(language == lang ? .black : .white)
                            .background(language == lang ? Color.yellow : Color.white.opacity(0.15),
                                        in: RoundedRectangle(cornerRadius: 12))
                    }
                    .accessibilityAddTraits(language == lang ? .isSelected : [])
                }
            } else {
                Label(mode == .iphone ? "iPhone" : "Ray-Ban Meta",
                      systemImage: mode == .iphone ? "iphone" : "eyeglasses")
                    .font(.footnote.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.5), in: Capsule())
                    .accessibilityHidden(true)
                Spacer()
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
            }
            .accessibilityLabel("Réglages de l'accompagnateur")
        }
    }

    private var idlePanel: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle().fill(.green).frame(width: 190, height: 190)
                Image(systemName: "figure.walk").font(.system(size: 90, weight: .bold))
                    .foregroundStyle(.white)
            }
            .shadow(color: .green.opacity(0.6), radius: 30)
            Text("VisionGuide").font(.system(size: 40, weight: .heavy)).foregroundStyle(.white)
            Text(language.holdPhone)
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.85))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Pendant le guidage : la distance du viseur en très grand, et la dernière phrase dite.
    private var runningPanel: some View {
        let center = distances[.center] ?? .infinity
        return VStack(spacing: 14) {
            Image(systemName: level.symbol)
                .font(.system(size: 64, weight: .bold))
            Text(center.isFinite && level != .none ? String(format: "%.1f m", center) : language.free)
                .font(.system(size: 88, weight: .heavy).monospacedDigit())
                .minimumScaleFactor(0.5)
            if !lastMessage.isEmpty {
                Text(lastMessage)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .environment(\.layoutDirection, language.isRightToLeft ? .rightToLeft : .leftToRight)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 20))
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 4)
        .allowsHitTesting(false)
        .accessibilityHidden(true)  // déjà dit à voix haute
    }

    /// Pour l'accompagnateur : langue, caméra, lunettes. Hors du chemin de l'utilisateur.
    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Langue des alertes") {
                    Picker("Langue", selection: $language) {
                        ForEach(Language.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Picker("Caméra", selection: $mode) {
                        ForEach(CameraMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isRunning)
                } header: {
                    Text("Caméra")
                } footer: {
                    Text(isRunning ? "Arrête le guidage pour changer de caméra." : engine.source.label)
                }
                if mode == .glasses {
                    Section("Lunettes Ray-Ban Meta") {
                        Text(glassesEngine.glasses.status)
                        if !glassesEngine.glasses.isRegistered {
                            Button("Connecter les lunettes") { glassesEngine.glasses.register() }
                        }
                        Button("Calibrer (objet à 1 m)") { glassesEngine.calibrate() }
                            .disabled(!glassesEngine.isRunning)
                    }
                }
                Section("Fonctionnement de l'IA") {
                    Text("Profondeur : LiDAR (iPhone) ou Depth Anything V2 (lunettes). Objets : Vision d'Apple. Le guidage choisit le danger le plus urgent et la direction libre.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Accompagnateur")
            .toolbar { Button("OK") { showSettings = false } }
        }
    }

    private func zoneTitle(_ zone: Zone) -> String {
        switch (zone, language) {
        case (.left, .french): return "Gauche"
        case (.center, .french): return "Devant"
        case (.right, .french): return "Droite"
        case (.left, .darija): return "ليسر"
        case (.center, .darija): return "قدام"
        case (.right, .darija): return "ليمن"
        case (.left, .arabic): return "يسار"
        case (.center, .arabic): return "أمام"
        case (.right, .arabic): return "يمين"
        }
    }

    private func toggle() {
        switch mode {
        case .iphone: engine.isRunning ? engine.stop() : engine.start()
        case .glasses: glassesEngine.isRunning ? glassesEngine.stop() : glassesEngine.start()
        }
    }
}

extension AlertLevel {
    var color: Color {
        switch self {
        case .none: return .green
        case .far: return .yellow
        case .near: return .orange
        case .danger: return .red
        }
    }

    var symbol: String {
        switch self {
        case .none: return "checkmark.circle.fill"
        case .far: return "exclamationmark.circle.fill"
        case .near: return "exclamationmark.triangle.fill"
        case .danger: return "hand.raised.fill"
        }
    }
}

/// La vidéo reçue des lunettes, en plein écran.
private struct GlassesVideoView: View {
    let frame: UIImage?
    let waiting: String

    var body: some View {
        ZStack {
            Color.black
            if let frame = frame {
                Image(uiImage: frame)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "eyeglasses").font(.system(size: 64))
                    Text(waiting)
                        .font(.headline)
                }
                .foregroundStyle(.white.opacity(0.7))
            }
        }
    }
}

private struct ZoneTile: View {
    let title: String
    let free: String
    let distance: Float

    var body: some View {
        let level = AlertLevel(distance: distance)
        VStack(spacing: 4) {
            Text(title).font(.caption.bold())
            Text(distance.isFinite ? String(format: "%.1f m", distance) : free)
                .font(.title2.monospacedDigit().bold())
        }
        .foregroundStyle(level == .far ? .black : .white)
        .frame(maxWidth: .infinity, minHeight: 70)
        .background((level == .none ? Color.gray : level.color).opacity(0.9),
                    in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Le viseur : le rectangle analysé et un point au centre, comme une mire.
private struct AimOverlay: View {
    /// Largeur ÷ hauteur de l'image affichée : 0,75 pour l'iPhone, 9/16 pour les lunettes.
    var imageAspect: CGFloat = 0.75

    var body: some View {
        GeometryReader { geo in
            // L'image remplit l'écran : elle déborde et est rognée.
            let imageWidth = max(geo.size.width, geo.size.height * imageAspect)
            let imageHeight = max(geo.size.height, geo.size.width / imageAspect)
            let w = imageWidth * CGFloat(Aim.horizontal.upperBound - Aim.horizontal.lowerBound)
            let h = imageHeight * CGFloat(Aim.vertical.upperBound - Aim.vertical.lowerBound)
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.white.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [10, 8]))
                    .frame(width: w, height: h)
                Circle()
                    .stroke(.white, lineWidth: 3)
                    .frame(width: 44, height: 44)
                    .shadow(radius: 2)
                Circle()
                    .fill(.red)
                    .frame(width: 10, height: 10)
            }
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }
}

private struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}
