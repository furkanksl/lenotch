import IslandCore
import SwiftUI

/// Compact ear indicator for `ActivityID.assistantReminder`.
struct AssistantReminderEar: View {
    let reminder: AssistantReminder?
    let side: EarSide
    @Environment(\.presenting) private var presenting

    var body: some View {
        switch side {
        case .left:
            Image(systemName: reminder?.kind == .scheduledBrief ? "sun.max.fill" : "bell.badge.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AssistantStyle.accent)
                .entrance(side, 0)
        case .right:
            let title = presenting
                ? "Reminder"
                : (reminder?.title.isEmpty == false ? reminder!.title : "Reminder")
            Text(title)
                .font(IslandType.ear)
                .lineLimit(1)
                .frame(maxWidth: 74, alignment: .trailing)
                .entrance(side, 0)
        }
    }
}

/// Interactive notch card (420 × 184) for due LeNotch Personal Assistant reminders and scheduled morning briefs.
struct AssistantReminderActivityCard: View {
    let reminder: AssistantReminder?
    let linkedEntityNames: [String]
    let onDone: () -> Void
    let onSnooze15m: () -> Void
    let onSnooze1h: () -> Void
    let onOpenInAssistant: () -> Void
    @Environment(\.presenting) private var presenting

    var body: some View {
        let isBrief = reminder?.kind == .scheduledBrief
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isBrief ? "sun.max.fill" : "bell.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AssistantStyle.accent)
                    .frame(width: 36, height: 36)
                    .background(AssistantStyle.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(presenting ? "Assistant reminder" : (reminder?.title ?? "Reminder"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AssistantStyle.primary)
                        .lineLimit(2)

                    Text(detail(isBrief: isBrief))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(AssistantStyle.secondary)
                        .lineLimit(1)

                    if !presenting, let notes = reminder?.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.system(size: 12))
                            .foregroundStyle(AssistantStyle.tertiary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                AssistantIconButton(symbol: "arrow.up.right", help: isBrief ? "Open the brief" : "Open in Assistant", size: 28, action: onOpenInAssistant)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                AssistantPillButton(title: isBrief ? "Dismiss" : "Done", symbol: "checkmark", kind: .primary, height: 30, action: onDone)
                if !isBrief {
                    AssistantPillButton(title: "15 min", symbol: "zzz", height: 30, action: onSnooze15m)
                        .help("Snooze 15 minutes")
                    AssistantPillButton(title: "1 hour", height: 30, action: onSnooze1h)
                        .help("Snooze 1 hour")
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// "Daily brief · 9:00 AM", "Reminder · 4:30 PM · Weekdays · LeNotch".
    private func detail(isBrief: Bool) -> String {
        var parts = [isBrief ? "Daily brief" : (reminder?.kind.label ?? "Reminder")]
        if let due = reminder?.effectiveTriggerDate {
            parts.append(due.formatted(date: .omitted, time: .shortened))
        }
        if let rec = reminder?.recurrence { parts.append(rec.shortLabel) }
        if !presenting { parts += linkedEntityNames.prefix(2) }
        return parts.joined(separator: " · ")
    }
}
