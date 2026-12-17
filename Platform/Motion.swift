import SwiftUI

// The few movements that say work is happening. All quiet, all slow, none glows, and every one stands still when
// Reduce Motion is on (System Settings › Accessibility › Display).

/// Light sweeping across a line of text while an AI is thinking or writing.
struct Shimmer: ViewModifier {
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion && !DebugSnapshots.stillFrames {
            content.overlay {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    let period = 2.4
                    let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, Palette.text.opacity(0.9), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: max(40, geo.size.width * 0.4))
                            .offset(x: (t * 1.8 - 0.4) * geo.size.width)
                    }
                }
                .mask(content)
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// A slow breath: a working AI's badge, a running task's dot.
struct Breathing: ViewModifier {
    var active = true
    var depth = 0.045
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion && !DebugSnapshots.stillFrames {
            TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                let phase = (sin(context.date.timeIntervalSinceReferenceDate * 2 * .pi / 2.6) + 1) / 2
                content
                    .scaleEffect(1 + depth * phase)
                    .opacity(1 - 0.22 * phase)
            }
        } else {
            content
        }
    }
}

/// A short stretch of the accent travelling round a rounded edge: the composer while a reply is being written.
struct TravellingEdge: ViewModifier {
    var active: Bool
    var cornerRadius: CGFloat
    var lineWidth: CGFloat = 1.2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if active {
                if reduceMotion || DebugSnapshots.stillFrames {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Palette.accent.opacity(0.55), lineWidth: lineWidth)
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                        let angle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.4) / 3.4 * 360
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(AngularGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .clear, location: 0.68),
                                .init(color: Palette.accent, location: 0.9),
                                .init(color: .clear, location: 1),
                            ], center: .center, angle: .degrees(angle)), lineWidth: lineWidth)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

/// The hairline that runs along the bottom of the title bar while tasks run, like a page loading.
struct WorkingLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            if reduceMotion || DebugSnapshots.stillFrames {
                Capsule().fill(Palette.accent.opacity(0.55)).frame(width: geo.size.width * 0.18, height: 2)
                    .offset(x: geo.size.width * 0.41)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 45)) { context in
                    let period = 2.6
                    let raw = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                    // Ease in and out, so it eases off one edge and settles into the other.
                    let t = raw < 0.5 ? 2 * raw * raw : 1 - pow(-2 * raw + 2, 2) / 2
                    let width = geo.size.width * 0.16
                    Capsule().fill(Palette.accent)
                        .frame(width: width, height: 2)
                        .offset(x: -width + t * (geo.size.width + width))
                }
            }
        }
        .frame(height: 2)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A tick that draws itself when it first appears: a check that passed, a task that merged.
struct DrawnCheck: View {
    var color: Color = Palette.pass
    var size: CGFloat = 11
    var lineWidth: CGFloat = 1.8
    @State private var drawn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CheckShape()
            .trim(from: 0, to: drawn || reduceMotion || DebugSnapshots.stillFrames ? 1 : 0)
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .onAppear { withAnimation(.easeOut(duration: 0.45).delay(0.05)) { drawn = true } }
            .accessibilityLabel("Passed")
    }
}

struct CheckShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + r.width * 0.12, y: r.minY + r.height * 0.55))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.4, y: r.minY + r.height * 0.82))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.9, y: r.minY + r.height * 0.2))
        return p
    }
}

extension AnyTransition {
    /// A check or verdict arriving: grows in with a small settle.
    static var tickIn: AnyTransition {
        .scale(scale: 0.4).combined(with: .opacity).animation(.spring(response: 0.32, dampingFraction: 0.62))
    }
    /// A card or verdict landing from just above.
    static var settle: AnyTransition {
        .move(edge: .top).combined(with: .opacity).animation(.spring(response: 0.4, dampingFraction: 0.82))
    }
}

extension View {
    func shimmer(_ active: Bool = true) -> some View { modifier(Shimmer(active: active)) }
    func breathing(_ active: Bool = true, depth: Double = 0.045) -> some View { modifier(Breathing(active: active, depth: depth)) }
    func travellingEdge(_ active: Bool, cornerRadius: CGFloat, lineWidth: CGFloat = 1.2) -> some View {
        modifier(TravellingEdge(active: active, cornerRadius: cornerRadius, lineWidth: lineWidth))
    }
    /// A rounded surface the window's work sits on.
    func island(_ fill: Color = Palette.base, radius: CGFloat = 12) -> some View {
        background(fill).clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
