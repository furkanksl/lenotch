import SwiftUI

/// Timing for the reply in progress: how long it has run, and how long since it last showed a sign
/// of life. Both tick on a one-second timeline rather than per token.
enum AssistantActivityClock {
    /// Quiet this long and the page says so, so a stuck reply never passes for a slow one.
    static let quietThreshold: TimeInterval = 20

    /// "8s", "1m 05s".
    static func format(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s < 60 ? "\(s)s" : "\(s / 60)m \(String(format: "%02d", s % 60))s"
    }

    @MainActor
    static func elapsed(_ coordinator: AssistantCoordinator, at date: Date) -> TimeInterval {
        coordinator.streamingStartedAt.map { date.timeIntervalSince($0) } ?? 0
    }

    @MainActor
    static func quiet(_ coordinator: AssistantCoordinator, at date: Date) -> TimeInterval {
        coordinator.lastProgressAt.map { date.timeIntervalSince($0) } ?? 0
    }
}

/// What the assistant is doing right now, beside the docked orb: the step, how long it has been
/// working, and a note once nothing has come back for a while.
struct AssistantActivityLine: View {
    let coordinator: AssistantCoordinator

    @Environment(\.revealed) private var revealed
    @Environment(\.islandMotion) private var motion

    var body: some View {
        let label = coordinator.streamingStatus.isEmpty ? "Thinking…" : coordinator.streamingStatus
        TimelineView(.animation(minimumInterval: 1, paused: !revealed)) { context in
            let elapsed = AssistantActivityClock.elapsed(coordinator, at: context.date)
            let quiet = AssistantActivityClock.quiet(coordinator, at: context.date)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                ShimmerText(text: label)
                    .id(label)
                    .transition(.blurFade)
                if elapsed >= 2 {
                    Text(AssistantActivityClock.format(elapsed))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.35))
                }
                if quiet >= AssistantActivityClock.quietThreshold {
                    Text("· no output for \(AssistantActivityClock.format(quiet))")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(IslandColor.brand.opacity(0.9))
                        .transition(.opacity)
                }
            }
            .lineLimit(1)
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.2)), value: label)
        .accessibilityElement(children: .combine)
    }
}

/// The centered stage's clock, beside its title, once the reply has been going for a moment.
struct AssistantElapsedText: View {
    let coordinator: AssistantCoordinator

    @Environment(\.revealed) private var revealed

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !revealed)) { context in
            let elapsed = AssistantActivityClock.elapsed(coordinator, at: context.date)
            Text(elapsed >= 2 ? AssistantActivityClock.format(elapsed) : "")
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(.white.opacity(0.35))
        }
    }
}

/// Under the centered stage's prompt: says so once nothing has come back for a while.
struct AssistantQuietNote: View {
    let coordinator: AssistantCoordinator

    @Environment(\.revealed) private var revealed

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !revealed)) { context in
            let quiet = AssistantActivityClock.quiet(coordinator, at: context.date)
            if quiet >= AssistantActivityClock.quietThreshold {
                Text("No output for \(AssistantActivityClock.format(quiet)). Stop to try again.")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(IslandColor.brand.opacity(0.9))
                    .multilineTextAlignment(.center)
            }
        }
    }
}

/// Text with a soft highlight sweeping across it: the familiar "still working" cue.
struct ShimmerText: View {
    let text: String
    var size: CGFloat = 12.5

    @Environment(\.revealed) private var revealed
    @Environment(\.islandMotion) private var motion

    var body: some View {
        if motion.reduce || motion.stills {
            label.foregroundStyle(.white.opacity(0.7))
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !revealed)) { context in
                let period = 1.8
                let p = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                // The gradient spans past both ends of the text, so the highlight enters and leaves cleanly.
                label.foregroundStyle(LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.45), location: max(0, p - 0.14)),
                        .init(color: .white.opacity(0.98), location: p),
                        .init(color: .white.opacity(0.45), location: min(1, p + 0.14)),
                    ],
                    startPoint: UnitPoint(x: -0.3, y: 0.5),
                    endPoint: UnitPoint(x: 1.3, y: 0.5)
                ))
            }
        }
    }

    private var label: some View {
        Text(text).font(.system(size: size, weight: .medium))
    }
}

/// A comet-tailed arc circling the docked orb while a reply is in progress.
struct BusyRing: View {
    let diameter: CGFloat

    @Environment(\.revealed) private var revealed
    @Environment(\.islandMotion) private var motion

    var body: some View {
        if motion.reduce || motion.stills {
            Circle()
                .stroke(IslandColor.brand.opacity(0.5), lineWidth: 1.2)
                .frame(width: diameter, height: diameter)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !revealed)) { context in
                let period = 1.1
                let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(
                        AngularGradient(
                            colors: [IslandColor.brand.opacity(0), IslandColor.brand],
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(0.3 * 360)
                        ),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                    )
                    .frame(width: diameter, height: diameter)
                    .rotationEffect(.degrees(turn * 360))
            }
        }
    }
}
