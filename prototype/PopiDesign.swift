import SwiftUI
import UIKit

enum PopiStyle {
    static let canvas = adaptive(0xF2F3F9, 0x141625)
    static let surface = adaptive(0xFFFFFF, 0x202438)
    static let ink = adaptive(0x1C2039, 0xF5F5FE)
    static let secondaryInk = adaptive(0x525970, 0xBDC3DE)
    static let accent = adaptive(0x4744AA, 0xB7B8FF)
    static let accentWash = adaptive(0xE5E6FA, 0x30335A)
    static let onAccent = adaptive(0xFFFFFF, 0x181B39)
    static let rule = adaptive(0xD8DAE8, 0x424960)
    static let recording = adaptive(0xB22946, 0xFF8DA2)
    static let success = adaptive(0x22664F, 0x8BDBB5)
    static let warning = adaptive(0x8F4C15, 0xFFC58E)

    // The prototype used these names across the app.
    static let jade = accent
    static let persimmon = adaptive(0xAE461F, 0xFFA78B)

    static func color(_ hex: UInt32) -> Color {
        Color(uiColor: rgb(hex))
    }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            rgb(traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255,
            alpha: 1
        )
    }
}

struct HootzPageHeader: View {
    let kicker: LocalizedStringKey
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(kicker, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(PopiStyle.accent)
            Text(title)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .foregroundStyle(PopiStyle.ink)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    func hootzPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        return padding(16)
            .background(PopiStyle.surface, in: shape)
            .overlay { shape.strokeBorder(PopiStyle.rule).allowsHitTesting(false) }
    }
}

enum PopiPose: Equatable {
    case idle, listening, paused, waiting, preparing, transcribing, ready, attention
}

/// Decorative companion. Its caller supplies a pose from the real capture and
/// queue state; this view never owns a recorder or reads microphone data.
struct PopiPerch: View {
    let pose: PopiPose

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var powerAllowsMotion = Self.hasMotionBudget
    @State private var previousPose: PopiPose?
    @State private var performanceBeat = false

    private var motionAllowed: Bool {
        !reduceMotion && scenePhase == .active && powerAllowsMotion
    }

    private static var hasMotionBudget: Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private struct Performance: Equatable {
        let pose: PopiPose
        let motionAllowed: Bool
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(PopiStyle.rule)
                .frame(height: 1)
                .padding(.bottom, 8)

            // The illustration is authored at 100 units. Its even center
            // keeps the paws aligned with the ledge at each layout size.
            ZStack {
                ZStack {
                    ear(near: true)
                    ear(near: false)
                }
                .rotationEffect(.degrees(tilt), anchor: .bottom)
                .offset(y: lift)

                PopiBearDrawing(part: .body, dark: colorScheme == .dark)
                    .rotationEffect(.degrees(tilt), anchor: .bottom)
                    .offset(y: lift)

                PopiBearDrawing(
                    part: .face(blink: pose == .idle && performanceBeat, gaze: gaze),
                    dark: colorScheme == .dark
                )
                .rotationEffect(.degrees(tilt), anchor: .bottom)
                .offset(y: lift)

                if pose == .transcribing {
                    PopiBearDrawing(part: .paper, dark: colorScheme == .dark)
                        .offset(y: performanceBeat ? -3 : 0)
                        .transition(.opacity)
                }

                PopiBearDrawing(part: .paws(covering: pose == .paused), dark: colorScheme == .dark)
            }
            .frame(width: 103, height: 103)
            .animation(motionAllowed ? .easeInOut(duration: 0.23) : nil, value: pose)
        }
        .frame(height: 108, alignment: .bottom)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            powerAllowsMotion = Self.hasMotionBudget
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            powerAllowsMotion = Self.hasMotionBudget
        }
        .task(id: Performance(pose: pose, motionAllowed: motionAllowed)) {
            await perform(pose: pose, allowsMotion: motionAllowed)
        }
    }

    private var tilt: Double {
        switch pose {
        case .listening: -5
        case .attention: 4
        case .ready: performanceBeat ? 3 : 0
        default: 0
        }
    }

    private func ear(near: Bool) -> some View {
        let listening = pose == .listening
        let beat = Animation.easeInOut(duration: 0.17).delay(near || !listening ? 0 : 0.045)
        return PopiBearDrawing(part: .ear(near: near), dark: colorScheme == .dark)
            .rotationEffect(.degrees(listening ? (near ? -9 : 9) : 0), anchor: .bottom)
            .offset(y: listening ? -4 : 0)
            .animation(motionAllowed ? beat : nil, value: listening)
    }

    private var lift: CGFloat {
        switch pose {
        case .listening: -4
        case .ready: performanceBeat ? 2 : 0
        default: 0
        }
    }

    private var gaze: CGFloat {
        switch pose {
        case .waiting, .preparing: 1.5
        case .transcribing: performanceBeat ? 1.5 : -1.5
        default: 0
        }
    }

    @MainActor
    private func perform(pose: PopiPose, allowsMotion: Bool) async {
        performanceBeat = false
        let oldPose = previousPose
        previousPose = pose
        guard allowsMotion else { return }

        do {
            switch pose {
            case .idle where oldPose == nil:
                try await Task.sleep(for: .milliseconds(260))
                performanceBeat = true
                try await Task.sleep(for: .milliseconds(110))
                performanceBeat = false
            case .ready where oldPose != nil && oldPose != .ready:
                withAnimation(.easeInOut(duration: 0.12)) { performanceBeat = true }
                try await Task.sleep(for: .milliseconds(120))
                withAnimation(.easeInOut(duration: 0.12)) { performanceBeat = false }
            case .transcribing:
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(4))
                    withAnimation(.easeInOut(duration: 0.7)) { performanceBeat = true }
                    try await Task.sleep(for: .milliseconds(900))
                    withAnimation(.easeInOut(duration: 0.6)) { performanceBeat = false }
                }
            default:
                break
            }
        } catch {
            // SwiftUI cancels the old performance on pose changes/disappearance.
        }
    }
}

private struct PopiBearDrawing: View {
    enum Part {
        case body
        case ear(near: Bool)
        case face(blink: Bool, gaze: CGFloat)
        case paper
        case paws(covering: Bool)
    }

    let part: Part
    let dark: Bool

    var body: some View {
        Canvas { original, size in
            var context = original
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            switch part {
            case .body:
                drawBody(in: context)
            case .ear(let near):
                drawEar(in: context, center: CGPoint(x: near ? 23 : 77, y: near ? 26 : 23))
            case .face(let blink, let gaze):
                drawFace(in: context, blink: blink, gaze: gaze)
            case .paper:
                drawPaper(in: context)
            case .paws(let covering):
                for x in covering ? [CGFloat(22), 78] : [CGFloat(31), 69] {
                    drawPaw(in: context, x: x, y: covering ? 32 : 89, covering: covering)
                }
            }
        }
    }

    private func drawBody(in context: GraphicsContext) {
        let head = Path { path in
            path.move(to: CGPoint(x: 14, y: 54))
            path.addQuadCurve(to: CGPoint(x: 35, y: 22), control: CGPoint(x: 16, y: 29))
            path.addQuadCurve(to: CGPoint(x: 65, y: 22), control: CGPoint(x: 50, y: 16))
            path.addQuadCurve(to: CGPoint(x: 86, y: 54), control: CGPoint(x: 84, y: 29))
            path.addQuadCurve(to: CGPoint(x: 74, y: 79), control: CGPoint(x: 89, y: 70))
            path.addQuadCurve(to: CGPoint(x: 26, y: 79), control: CGPoint(x: 50, y: 91))
            path.addQuadCurve(to: CGPoint(x: 14, y: 54), control: CGPoint(x: 11, y: 70))
            path.closeSubpath()
        }
        context.fill(
            Path(roundedRect: CGRect(x: 27, y: 68, width: 47, height: 22), cornerRadius: 11),
            with: .color(PopiStyle.color(0xC99A68))
        )
        fill(context, polygon([CGPoint(x: 69, y: 72), CGPoint(x: 84, y: 70), CGPoint(x: 87, y: 83), CGPoint(x: 71, y: 85)]), 0xFA582E)
        context.fill(head, with: fur(from: CGPoint(x: 35, y: 24), to: CGPoint(x: 69, y: 87)))
        var facets = context
        facets.clip(to: head)
        fill(facets, polygon([CGPoint(x: 9, y: 50), CGPoint(x: 33, y: 58), CGPoint(x: 44, y: 85), CGPoint(x: 21, y: 83)]), 0xAD714C, opacity: 0.2)
        fill(facets, polygon([CGPoint(x: 91, y: 49), CGPoint(x: 66, y: 59), CGPoint(x: 57, y: 86), CGPoint(x: 82, y: 79)]), 0x86573D, opacity: 0.2)
        fleece(in: facets, bounds: CGRect(x: 12, y: 20, width: 76, height: 65), seed: 13)
    }

    private func drawEar(in context: GraphicsContext, center: CGPoint) {
        let ear = Path(ellipseIn: CGRect(x: center.x - 13, y: center.y - 13, width: 26, height: 26))
        context.fill(ear, with: fur(from: CGPoint(x: center.x - 6, y: center.y - 10), to: CGPoint(x: center.x + 9, y: center.y + 12)))
        fill(context, Path(ellipseIn: CGRect(x: center.x - 7.5, y: center.y - 7.5, width: 15, height: 15)), dark ? 0xAF6959 : 0xD99577)
        var fringe = context
        fringe.clip(to: ear)
        fleece(in: fringe, bounds: CGRect(x: center.x - 13, y: center.y - 13, width: 26, height: 26), seed: Int(center.x))
    }

    private func drawFace(in context: GraphicsContext, blink: Bool, gaze: CGFloat) {
        fill(context, Path(ellipseIn: CGRect(x: 33, y: 52, width: 34, height: 22)), dark ? 0xDEC29F : 0xFFF1D9)
        for x in [CGFloat(36), 64] {
            let eye = CGRect(x: x - 2.7 + gaze, y: blink ? 46 : 43, width: 5.4, height: blink ? 1.5 : 7)
            fill(context, Path(ellipseIn: eye), 0x32261F)
            if !blink {
                fill(context, Path(ellipseIn: CGRect(x: eye.minX + 1, y: eye.minY + 1, width: 1.6, height: 1.6)), 0xFFF4DC)
            }
        }
        let nose = Path { path in
            path.move(to: CGPoint(x: 45, y: 57))
            path.addQuadCurve(to: CGPoint(x: 55, y: 57), control: CGPoint(x: 50, y: 53))
            path.addQuadCurve(to: CGPoint(x: 50, y: 62), control: CGPoint(x: 56, y: 59))
            path.addQuadCurve(to: CGPoint(x: 45, y: 57), control: CGPoint(x: 44, y: 59))
        }
        fill(context, nose, 0x32261F)
        let mouth = Path { path in
            path.move(to: CGPoint(x: 50, y: 61))
            path.addLine(to: CGPoint(x: 50, y: 65))
            path.addQuadCurve(to: CGPoint(x: 44, y: 67), control: CGPoint(x: 47, y: 69))
            path.move(to: CGPoint(x: 50, y: 65))
            path.addQuadCurve(to: CGPoint(x: 56, y: 67), control: CGPoint(x: 53, y: 69))
        }
        context.stroke(mouth, with: .color(PopiStyle.color(0x69463C)), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
    }

    private func drawPaw(in context: GraphicsContext, x: CGFloat, y: CGFloat, covering: Bool) {
        let paw = Path(roundedRect: CGRect(x: x - 9, y: y - 7, width: 18, height: covering ? 22 : 15), cornerRadius: 8)
        context.fill(paw, with: fur(from: CGPoint(x: x - 4, y: y - 7), to: CGPoint(x: x + 5, y: y + 13)))
        var fleeceContext = context
        fleeceContext.clip(to: paw)
        fleece(in: fleeceContext, bounds: CGRect(x: x - 9, y: y - 7, width: 18, height: 22), seed: Int(x))
        let seams = Path { path in
            for offset in [CGFloat(-3), 2] {
                path.move(to: CGPoint(x: x + offset, y: y + 2))
                path.addQuadCurve(to: CGPoint(x: x + offset, y: y + 5), control: CGPoint(x: x + offset - 1, y: y + 4))
            }
        }
        context.stroke(seams, with: .color(PopiStyle.color(0x8D6248).opacity(0.55)), style: StrokeStyle(lineWidth: 0.7, lineCap: .round))
    }

    private func drawPaper(in context: GraphicsContext) {
        fill(context, polygon([CGPoint(x: 35, y: 72), CGPoint(x: 65, y: 71), CGPoint(x: 65, y: 94), CGPoint(x: 36, y: 94)]), dark ? 0xE8D9BE : 0xFFF4DD)
        fill(context, Path(roundedRect: CGRect(x: 41, y: 78, width: 18, height: 1.6), cornerRadius: 0.8), 0x59534C)
        fill(context, Path(roundedRect: CGRect(x: 41, y: 82, width: 13, height: 1.6), cornerRadius: 0.8), 0x59534C)
        fill(context, Path(roundedRect: CGRect(x: 51, y: 86, width: 8, height: 2), cornerRadius: 1), 0xFA582E)
    }

    private func fur(from start: CGPoint, to end: CGPoint) -> GraphicsContext.Shading {
        .linearGradient(
            Gradient(colors: [
                PopiStyle.color(dark ? 0xEAD5B2 : 0xFFF1D7),
                PopiStyle.color(dark ? 0xDAB990 : 0xF3E3C8),
                PopiStyle.color(dark ? 0xB88158 : 0xCF9F71)
            ]),
            startPoint: start,
            endPoint: end
        )
    }

    private func fleece(in context: GraphicsContext, bounds: CGRect, seed: Int) {
        let count = Int(bounds.width * bounds.height / 9)
        // Deterministic fibers stay anchored to the toy as its pose changes.
        var light = Path()
        var shadow = Path()
        for index in 0..<count {
            let x = CGFloat((index * 2371 + seed * 13) % 2999) / 2999
            let y = CGFloat((index * 1597 + seed * 97) % 2801) / 2801
            let start = CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
            let end = CGPoint(x: start.x + y * 0.85, y: start.y + 0.4 + x * 0.75)
            if index.isMultiple(of: 3) {
                shadow.move(to: start)
                shadow.addLine(to: end)
            } else {
                light.move(to: start)
                light.addLine(to: end)
            }
        }
        context.stroke(light, with: .color(.white.opacity(0.38)), style: StrokeStyle(lineWidth: 0.55, lineCap: .round))
        context.stroke(shadow, with: .color(PopiStyle.color(0x805538).opacity(0.2)), style: StrokeStyle(lineWidth: 0.5, lineCap: .round))
    }

    private func fill(_ context: GraphicsContext, _ path: Path, _ color: UInt32, opacity: Double = 1) {
        context.fill(path, with: .color(PopiStyle.color(color).opacity(opacity)))
    }

    private func polygon(_ points: [CGPoint]) -> Path {
        Path { path in
            path.addLines(points)
            path.closeSubpath()
        }
    }
}
