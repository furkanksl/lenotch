import SwiftUI

/// The Assistant's orb. It is always drawn at `diameter` and scaled by its container, so it can fly
/// between the centered "your turn" stage and its docked top-left corner as one object.
///
/// A soft ember lit from within, in the app icon's palette: a warm light pool drifting over a deeper
/// core, with a rim of light along its lower edge. Only two things move it: the microphone's level
/// while you talk, and a slow churn while the assistant is busy. At rest it is perfectly still, so no
/// idle timer runs.
struct AssistantOrb: View {
    enum Mood: Equatable {
        case resting
        case listening
        case busy
        case muted
    }

    static let diameter: CGFloat = 88

    let mood: Mood
    var level: Double = 0

    @Environment(\.islandMotion) private var motion
    @Environment(\.revealed) private var revealed
    @State private var busySince: Date?

    private var swirling: Bool { mood == .busy && !motion.reduce && !motion.stills }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !swirling || !revealed)) { context in
            let t = swirling ? max(0, context.date.timeIntervalSince(busySince ?? context.date)) : 0
            sphere(t: t)
        }
        .onChange(of: swirling, initial: true) { _, on in busySince = on ? Date() : nil }
        .accessibilityHidden(true)
    }

    // MARK: - Drawing

    private func sphere(t: Double) -> some View {
        let d = Self.diameter
        let e = energy
        // Eases the churn in over its first 0.8 s so it never starts with a jolt.
        let ramp = 1 - pow(1 - min(1, t / 0.8), 3)
        let spin = ramp * t * 1.6
        let wobble = ramp * sin(t * 2.1) * 0.04

        // The light pool and the ember circle each other while busy, and lean apart as you speak.
        let light = CGPoint(x: -0.13 + 0.09 * sin(spin) - e * 0.03, y: -0.17 + 0.07 * cos(spin) - e * 0.04)
        let ember = CGPoint(x: 0.17 - 0.1 * sin(spin * 0.8 + 0.7), y: 0.22 - 0.07 * cos(spin * 0.8 + 0.7) + e * 0.03)

        return ZStack {
            // Core: warm orange falling into a deep red-orange at the edge.
            Circle()
                .fill(RadialGradient(
                    colors: [Color(hex: "#FF9A57"), Color(hex: "#F4621F"), Color(hex: "#C2370C"), Color(hex: "#7A1E05")],
                    center: UnitPoint(x: 0.44, y: 0.4),
                    startRadius: 0,
                    endRadius: d * 0.6
                ))

            // Ember: the deeper, redder current.
            Circle()
                .fill(Color(hex: "#E2400F").opacity(0.85))
                .frame(width: d * 0.72, height: d * 0.72)
                .offset(x: d * ember.x, y: d * ember.y)
                .blur(radius: d * 0.13)

            // Light pool: cream-peach glow, the orb's "face".
            Circle()
                .fill(Color(hex: "#FFD4AE").opacity(0.85 + e * 0.15))
                .frame(width: d * (0.56 + e * 0.08), height: d * (0.5 + e * 0.08))
                .offset(x: d * light.x, y: d * light.y)
                .blur(radius: d * 0.12)
        }
        .frame(width: d, height: d)
        .clipShape(Circle())
        // Rim light along the lower edge, and a faint cool edge on top, so it reads as a lit sphere.
        .overlay {
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .white.opacity(0.02), Color(hex: "#FFB27A").opacity(0.55)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: d * 0.012
                )
                .blur(radius: d * 0.004)
        }
        .background {
            Circle()
                .fill(Color(hex: "#FF6A22").opacity(glowOpacity + e * 0.3))
                .scaleEffect(1.05 + e * 0.25)
                .blur(radius: d * 0.18)
        }
        .scaleEffect(1 + e * 0.07 + wobble * 0.5)
        .saturation(mood == .muted ? 0.2 : 1)
        .opacity(mood == .muted ? 0.5 : 1)
        .animation(motion.stills ? nil : .spring(response: 0.22, dampingFraction: 0.7), value: e)
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.45)), value: swirling)
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.25)), value: mood)
    }

    private var glowOpacity: Double {
        switch mood {
        case .resting: 0.22
        case .listening: 0.34
        case .busy: 0.3
        case .muted: 0.05
        }
    }

    private var energy: Double {
        guard mood == .listening, level.isFinite, !motion.stills else { return 0 }
        return min(1, max(0, level))
    }
}
