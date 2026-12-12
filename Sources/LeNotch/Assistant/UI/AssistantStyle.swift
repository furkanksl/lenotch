import SwiftUI

/// The Assistant's small design system: one type scale, three text tones, one surface and one accent.
/// Every panel and component builds on these, so the card reads as a single, quiet piece.
enum AssistantStyle {
    // Text tones.
    static let primary = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.5)
    static let tertiary = Color.white.opacity(0.32)

    // Surfaces.
    static let surface = Color.white.opacity(0.055)
    static let surfaceHover = Color.white.opacity(0.085)
    static let hairline = Color.white.opacity(0.07)
    static let field = Color.white.opacity(0.07)

    /// The one accent: LeNotch orange, used for state (overdue, listening) and never for decoration.
    static let accent = IslandColor.brand

    static let groupRadius: CGFloat = 14
    static let rowHeight: CGFloat = 44

    // Type.
    static let body = Font.system(size: 13)
    static let bodyMedium = Font.system(size: 13, weight: .medium)
    static let caption = Font.system(size: 11.5)
    static let label = Font.system(size: 11.5, weight: .medium)
}

// MARK: - Grouped List

/// A grouped list in the macOS settings manner: one rounded surface, rows split by inset hairlines.
/// Rows sit flush on it; the group, not each row, is the card.
struct AssistantGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AssistantStyle.surface, in: RoundedRectangle(cornerRadius: AssistantStyle.groupRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AssistantStyle.groupRadius, style: .continuous)
                .strokeBorder(AssistantStyle.hairline, lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: AssistantStyle.groupRadius, style: .continuous))
    }
}

/// The hairline between two rows of a group, inset to line up with the rows' text.
struct AssistantDivider: View {
    var inset: CGFloat = 44

    var body: some View {
        Rectangle()
            .fill(AssistantStyle.hairline)
            .frame(height: 0.5)
            .padding(.leading, inset)
    }
}

/// Lays out `items` in a group with dividers between them.
struct AssistantGroupList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var dividerInset: CGFloat = 44
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        AssistantGroup {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { AssistantDivider(inset: dividerInset) }
                row(item)
            }
        }
    }
}

/// A section's quiet label, sentence case, with an optional trailing action.
struct AssistantSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AssistantStyle.tertiary)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 4)
    }
}

extension AssistantSectionHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.title = title
        self.trailing = { EmptyView() }
    }
}

/// A rounded-square glyph tile at the head of a row: monochrome unless it carries state.
struct AssistantGlyph: View {
    let symbol: String
    var tint: Color = .white.opacity(0.7)
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
    }
}

// MARK: - Buttons

/// A bare icon that gains a soft circle under the pointer: the header's and rows' secondary actions.
struct AssistantIconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 26
    var weight: Font.Weight = .semibold
    var dot = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.44, weight: weight))
                .foregroundStyle(.white.opacity(hovering ? 0.92 : 0.55))
                .frame(width: size, height: size)
                .background(.white.opacity(hovering ? 0.1 : 0), in: Circle())
                .overlay(alignment: .topTrailing) {
                    if dot {
                        Circle()
                            .fill(AssistantStyle.accent)
                            .frame(width: 6, height: 6)
                            .offset(x: -2, y: 2)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.9, hover: 1))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A capsule text button. `.primary` is white on black, the one thing to press; `.secondary` is quiet.
struct AssistantPillButton: View {
    enum Kind { case primary, secondary }

    let title: String
    var symbol: String? = nil
    var kind: Kind = .secondary
    var height: CGFloat = 26
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(kind == .primary ? Color.black : .white.opacity(0.9))
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(background, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.96, hover: 1))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .fixedSize()
    }

    private var background: Color {
        switch kind {
        case .primary: .white.opacity(hovering ? 1 : 0.92)
        case .secondary: .white.opacity(hovering ? 0.14 : 0.09)
        }
    }
}

/// A round check: hollow while open, filled once done. The reminders' and to-dos' toggle.
struct AssistantCheck: View {
    let done: Bool
    var urgent = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(ringColor, lineWidth: 1.3)
                if done {
                    Circle().fill(.white.opacity(0.85))
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .heavy))
                        .foregroundStyle(.black)
                } else if hovering {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .heavy))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .frame(width: 18, height: 18)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.88, hover: 1))
        .onHover { hovering = $0 }
        .help(done ? "Done" : "Mark done")
    }

    private var ringColor: Color {
        if done { return .white.opacity(0.85) }
        if urgent { return AssistantStyle.accent }
        return .white.opacity(hovering ? 0.6 : 0.32)
    }
}

/// Tracks the pointer over a row so its secondary actions can appear only when wanted.
struct AssistantHoverRow<Content: View>: View {
    var padding = EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8)
    var minHeight: CGFloat = AssistantStyle.rowHeight
    @ViewBuilder let content: (_ hovering: Bool) -> Content

    @State private var hovering = false

    var body: some View {
        content(hovering)
            .padding(padding)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .background(hovering ? Color.white.opacity(0.03) : .clear)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: - Dates

enum AssistantDates {
    /// "Today, 4:11 PM", "Tomorrow, 9:00 AM", "Yesterday, …", else "Mon, Dec 15, 9:00 AM".
    static func friendly(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        ReminderRowCard.friendly(date, now: now, calendar: calendar)
    }
}
