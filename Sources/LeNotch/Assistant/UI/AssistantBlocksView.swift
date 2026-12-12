import AppKit
import SwiftUI

// MARK: - Block Switch

struct AssistantBlockView: View {
    let block: AssistantUIBlock
    let turnID: String?
    let coordinator: AssistantCoordinator
    let requestKeyboard: () -> Void

    var body: some View {
        switch block {
        case .markdown(_, let text):
            AssistantTextBlock(text: text)
        case .proposalBatch(_, let batchID):
            ProposalStackBlock(
                batchID: batchID,
                proposals: coordinator.proposalsByBatch[batchID] ?? [],
                onApprove: { coordinator.approveProposal($0) },
                onDismiss: { coordinator.dismissProposal($0) },
                onApproveAll: { coordinator.approveAllInBatch(batchID) },
                onUpdate: { coordinator.updateProposal($0) },
                requestKeyboard: requestKeyboard
            )
            .task(id: batchID) {
                if coordinator.proposalsByBatch[batchID] == nil {
                    await coordinator.loadProposals(batchID: batchID)
                }
            }
        case .dailyBrief(_, let brief):
            DailyBriefBlock(
                brief: brief,
                onCompleteReminder: { coordinator.completeReminder($0) },
                onSnoozeReminder: { coordinator.snoozeReminder($0, minutes: 15) },
                onOpenNote: { id in coordinator.onOpenNotes?(UUID(uuidString: id)) },
                onOpenTodos: { coordinator.onOpenTodo?() },
                onOpenEntity: { id in
                    coordinator.openEntityGraph(id: id)
                    coordinator.activeTab = .memory
                }
            )
        case .reminders(_, let title, let reminders):
            VStack(alignment: .leading, spacing: 6) {
                AssistantSectionHeader(title)
                AssistantGroupList(items: reminders) { reminder in
                    ReminderRowCard(
                        reminder: reminder,
                        onDone: { coordinator.completeReminder(reminder.id) },
                        onSnooze: { mins in coordinator.snoozeReminder(reminder.id, minutes: mins) },
                        onSnoozeTomorrow: { coordinator.snoozeReminderTomorrow(reminder.id) },
                        onDelete: { coordinator.deleteReminder(reminder.id) }
                    )
                }
            }
        case .entityGraph(_, let graph):
            EntityGraphCard(
                graph: graph,
                onOpenNote: { id in coordinator.onOpenNotes?(UUID(uuidString: id)) },
                onOpenTodos: { coordinator.onOpenTodo?() },
                onSelectEntity: { id in coordinator.openEntityGraph(id: id) },
                onCompleteReminder: { coordinator.completeReminder($0) },
                onDeleteMemory: { coordinator.deleteMemory($0) }
            )
        case .searchResults(_, let query, let hits):
            MemorySearchResultsBlock(
                query: query,
                hits: hits,
                onOpenNote: { id in coordinator.onOpenNotes?(UUID(uuidString: id)) },
                onOpenTodos: { coordinator.onOpenTodo?() },
                onOpenEntity: { id in
                    coordinator.openEntityGraph(id: id)
                    coordinator.activeTab = .memory
                }
            )
        case .webSources(_, let sources):
            WebSourcesBlock(sources: sources)
        case .actionConfirm(let blockID, let action):
            ActionConfirmBlock(
                action: action,
                onRun: { coordinator.confirmMacAction(turnID: turnID, blockID: blockID, action: action) },
                onCancel: { coordinator.cancelMacAction(turnID: turnID, blockID: blockID, action: action) }
            )
        case .toolTrace(_, let summary, let steps):
            ToolTraceBlock(summary: summary, steps: steps)
        }
    }
}

// MARK: - 1. AssistantTextBlock

/// The answer's words, set plainly on the island: no bubble, just readable Markdown.
struct AssistantTextBlock: View {
    let text: String

    var body: some View {
        AssistantMarkdownView(text: text, bodySize: 13.5)
    }
}

// MARK: - 2. ProposalStackBlock

/// Changes the assistant wants to make, as one grouped list. Nothing is saved until you approve.
struct ProposalStackBlock: View {
    let batchID: String
    let proposals: [AssistantProposal]
    let onApprove: (AssistantProposal) -> Void
    let onDismiss: (AssistantProposal) -> Void
    let onApproveAll: () -> Void
    let onUpdate: (AssistantProposal) -> Void
    let requestKeyboard: () -> Void

    @Environment(\.islandMotion) private var motion

    private var pendingCount: Int {
        proposals.filter { $0.status == .pending }.count
    }

    var body: some View {
        Group {
            if proposals.isEmpty {
                Text("Loading…")
                    .font(AssistantStyle.caption)
                    .foregroundStyle(AssistantStyle.tertiary)
            } else {
                AssistantGroup {
                    // A header only when there's a choice to make about several at once.
                    if pendingCount > 1 {
                        HStack(spacing: 8) {
                            Text("\(pendingCount) changes to review")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AssistantStyle.secondary)
                            Spacer(minLength: 0)
                            AssistantPillButton(title: "Approve all", kind: .primary, height: 24, action: onApproveAll)
                                .help("Approve all (⌘↩)")
                        }
                        .padding(.leading, 12).padding(.trailing, 8)
                        .frame(height: 40)
                        .transition(.opacity)
                        AssistantDivider(inset: 0)
                    }

                    ForEach(Array(proposals.enumerated()), id: \.element.id) { index, proposal in
                        if index > 0 { AssistantDivider(inset: 46) }
                        ProposalRowCard(
                            proposal: proposal,
                            onApprove: { onApprove(proposal) },
                            onDismiss: { onDismiss(proposal) },
                            onUpdate: onUpdate,
                            requestKeyboard: requestKeyboard
                        )
                    }
                }
            }
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.2)), value: pendingCount)
    }
}

private struct ProposalRowCard: View {
    let proposal: AssistantProposal
    let onApprove: () -> Void
    let onDismiss: () -> Void
    let onUpdate: (AssistantProposal) -> Void
    let requestKeyboard: () -> Void

    @State private var editing = false
    @State private var hovering = false
    @State private var draftTitle = ""
    @State private var draftBody = ""
    @State private var draftEntity = ""
    @State private var draftDueDate = Date()
    @Environment(\.islandMotion) private var motion

    private var isTimed: Bool {
        proposal.actionType == .createReminder || proposal.actionType == .createScheduledJob
    }

    /// What, when and where, in a few words: "Reminder · Tomorrow, 4:11 PM · Reschedule the cleaning".
    private var detail: String {
        var parts = [proposal.actionType.badgeLabel]
        let body = (proposal.payload.body ?? proposal.payload.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if isTimed, let due = proposal.payload.dueAt {
            var when = AssistantDates.friendly(due)
            if let rec = proposal.payload.recurrence { when += " · \(rec.shortLabel)" }
            parts.append(when)
            if !body.isEmpty { parts.append(body) }
        } else if proposal.actionType == .createTodo {
            parts.append(proposal.payload.todoListTitle ?? TodoStore.starterListTitle)
        } else {
            let preview = proposal.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !preview.isEmpty { parts.append(preview) }
        }
        parts += proposal.targetEntityNames.prefix(2)
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if proposal.status == .approved || proposal.status == .dismissed {
                settledRow
            } else {
                openRow
            }
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.18)), value: proposal.status)
    }

    private var openRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                AssistantGlyph(symbol: proposal.actionType.systemImage)

                Button(action: toggleEditing) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(proposal.title)
                                .font(AssistantStyle.bodyMedium)
                                .foregroundStyle(AssistantStyle.primary)
                                .lineLimit(2)
                            if hovering && proposal.status == .pending && !editing {
                                Image(systemName: "pencil")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(AssistantStyle.tertiary)
                                    .transition(.opacity)
                            }
                        }
                        Text(detail)
                            .font(AssistantStyle.caption)
                            .foregroundStyle(AssistantStyle.secondary)
                            .lineLimit(1)
                        if let err = proposal.errorText, !err.isEmpty {
                            Text(err)
                                .font(.system(size: 11))
                                .foregroundStyle(IslandColor.red)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(proposal.status != .pending)
                .help(proposal.status == .pending ? "Edit before saving" : "")

                trailingControls
            }

            if editing && proposal.status == .pending {
                inlineEditor
                    .padding(.leading, 36)
                    .transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .padding(.leading, 10).padding(.trailing, 8).padding(.vertical, 9)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.18)), value: editing)
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.12)), value: hovering)
    }

    /// Decided: one quiet line, so a settled list doesn't crowd the answer.
    private var settledRow: some View {
        let approved = proposal.status == .approved
        return HStack(spacing: 10) {
            AssistantGlyph(symbol: proposal.actionType.systemImage, tint: .white.opacity(0.35))
            Text(proposal.title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(approved ? 0.6 : 0.3))
                .strikethrough(!approved, color: .white.opacity(0.3))
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                if approved {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                }
                Text(approved ? "Saved" : "Dismissed")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(approved ? IslandColor.green.opacity(0.85) : AssistantStyle.tertiary)
            .padding(.trailing, 4)
        }
        .padding(.leading, 10).padding(.trailing, 8)
        .frame(minHeight: 42)
        .transition(.opacity)
    }

    private func toggleEditing() {
        if !editing {
            draftTitle = proposal.title
            draftBody = proposal.payload.body ?? proposal.payload.notes ?? ""
            draftEntity = proposal.targetEntityNames.first ?? ""
            draftDueDate = proposal.payload.dueAt ?? Date().addingTimeInterval(3600)
            requestKeyboard()
        }
        editing.toggle()
    }

    @ViewBuilder private var trailingControls: some View {
        switch proposal.status {
        case .pending:
            HStack(spacing: 2) {
                AssistantIconButton(symbol: "xmark", help: "Dismiss", size: 26, weight: .bold, action: onDismiss)

                Button(action: onApprove) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 26, height: 26)
                        .background(.white.opacity(0.92), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle(pressed: 0.88, hover: 1.06))
                .help("Approve")
                .accessibilityLabel("Approve")
            }
            .transition(.opacity)

        case .approved, .dismissed:
            EmptyView()

        case .failed:
            AssistantPillButton(title: "Retry", height: 24, action: onApprove)
        }
    }

    private var inlineEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            editorField("Title", text: $draftTitle, size: 12.5)
            editorField("Details", text: $draftBody, size: 12)

            HStack(spacing: 6) {
                editorField("Project or person", text: $draftEntity, size: 12)

                if isTimed {
                    DatePicker("", selection: $draftDueDate, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                        .datePickerStyle(.compact)
                        .controlSize(.small)
                }

                AssistantPillButton(title: "Save", kind: .primary, height: 26, action: saveEdit)
            }
        }
    }

    private func editorField(_ prompt: String, text: Binding<String>, size: CGFloat) -> some View {
        TextField("", text: text, prompt: Text(prompt).foregroundStyle(AssistantStyle.tertiary))
            .textFieldStyle(.plain)
            .font(.system(size: size))
            .padding(.horizontal, 10).frame(height: 28)
            .background(AssistantStyle.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onTapGesture { requestKeyboard() }
    }

    private func saveEdit() {
        var updated = proposal
        let cleanTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty {
            updated.title = cleanTitle
            updated.payload.title = cleanTitle
        }
        updated.payload.body = draftBody
        updated.payload.notes = draftBody
        let cleanEntity = draftEntity.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.targetEntityNames = cleanEntity.isEmpty ? [] : [cleanEntity]
        updated.payload.linkedEntityNames = updated.targetEntityNames
        if isTimed {
            updated.payload.dueAt = draftDueDate
            updated.previewText = draftDueDate.formatted(date: .abbreviated, time: .shortened)
                + (draftBody.isEmpty ? "" : " — \(draftBody)")
        } else {
            updated.previewText = draftBody
        }
        onUpdate(updated)
        editing = false
    }
}

// MARK: - 3. DailyBriefBlock

struct DailyBriefBlock: View {
    let brief: DailyBriefSnapshot
    let onCompleteReminder: (String) -> Void
    let onSnoozeReminder: (String) -> Void
    let onOpenNote: (String) -> Void
    let onOpenTodos: () -> Void
    let onOpenEntity: (String) -> Void
    @Environment(\.presenting) private var presenting

    private var dueReminders: [AssistantReminder] {
        Array((brief.overdueReminders + brief.dueTodayReminders).prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // One line says how the day looks; the sections below hold the details.
            Text(overview)
                .font(AssistantStyle.body)
                .foregroundStyle(AssistantStyle.secondary)
                .padding(.horizontal, 4)

            if let summary = brief.aiSummary, !summary.isEmpty {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AssistantStyle.accent)
                        .padding(.top, 2)
                    if presenting {
                        Text("Hidden while presenting")
                            .font(AssistantStyle.body)
                            .foregroundStyle(AssistantStyle.secondary)
                    } else {
                        AssistantMarkdownView(text: summary, bodySize: 13)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AssistantStyle.surface, in: RoundedRectangle(cornerRadius: AssistantStyle.groupRadius, style: .continuous))
            }

            if !brief.agenda.isEmpty {
                section("Next up") {
                    AssistantGroupList(items: Array(brief.agenda.prefix(5)), dividerInset: 24) { row in
                        HStack(spacing: 11) {
                            Capsule()
                                .fill(Color(hex: row.colorHex))
                                .frame(width: 3, height: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(presenting ? "Calendar event" : row.title)
                                    .font(AssistantStyle.bodyMedium)
                                    .foregroundStyle(AssistantStyle.primary)
                                    .lineLimit(1)
                                Text(agendaTime(row))
                                    .font(AssistantStyle.caption.monospacedDigit())
                                    .foregroundStyle(AssistantStyle.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: AssistantStyle.rowHeight)
                    }
                }
            }

            if !dueReminders.isEmpty {
                section("Reminders") {
                    AssistantGroupList(items: dueReminders, dividerInset: 42) { rem in
                        let overdue = brief.overdueReminders.contains(where: { $0.id == rem.id })
                        AssistantHoverRow(padding: EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 8)) { hovering in
                            HStack(spacing: 8) {
                                AssistantCheck(done: false, urgent: overdue) { onCompleteReminder(rem.id) }
                                Text(presenting ? "Reminder" : rem.title)
                                    .font(AssistantStyle.bodyMedium)
                                    .foregroundStyle(AssistantStyle.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if hovering {
                                    AssistantPillButton(title: "15 min", symbol: "zzz", height: 22) { onSnoozeReminder(rem.id) }
                                        .help("Snooze 15 minutes")
                                        .transition(.opacity)
                                }
                                Text(rem.effectiveTriggerDate.formatted(date: .omitted, time: .shortened))
                                    .font(AssistantStyle.caption.monospacedDigit())
                                    .foregroundStyle(overdue ? AssistantStyle.accent : AssistantStyle.secondary)
                            }
                        }
                    }
                }
            }

            if !brief.projectGroups.isEmpty {
                section("Projects in focus") {
                    AssistantGroupList(items: Array(brief.projectGroups.prefix(3)), dividerInset: 46) { group in
                        Button { onOpenEntity(group.entity.id) } label: {
                            HStack(spacing: 10) {
                                AssistantGlyph(symbol: group.entity.iconName ?? group.entity.kind.defaultIcon,
                                               tint: Color(hex: group.entity.colorHex ?? group.entity.kind.defaultColorHex))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(group.entity.name)
                                        .font(AssistantStyle.bodyMedium)
                                        .foregroundStyle(AssistantStyle.primary)
                                    Text(projectDetail(group))
                                        .font(AssistantStyle.caption)
                                        .foregroundStyle(AssistantStyle.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(AssistantStyle.tertiary)
                            }
                            .padding(.leading, 10).padding(.trailing, 12)
                            .frame(minHeight: AssistantStyle.rowHeight + 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if !brief.openTodos.isEmpty {
                section("Open to-dos", action: ("Open To-do", onOpenTodos)) {
                    AssistantGroupList(items: Array(brief.openTodos.prefix(4)), dividerInset: 36) { todo in
                        Button(action: onOpenTodos) {
                            HStack(spacing: 10) {
                                Circle()
                                    .strokeBorder(.white.opacity(0.32), lineWidth: 1.3)
                                    .frame(width: 16, height: 16)
                                Text(presenting ? "Task" : todo.title)
                                    .font(AssistantStyle.body)
                                    .foregroundStyle(AssistantStyle.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(todo.listTitle)
                                    .font(AssistantStyle.caption)
                                    .foregroundStyle(AssistantStyle.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 38)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func section<Content: View>(
        _ title: String,
        action: (String, () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AssistantSectionHeader(title: title) {
                if let action {
                    Button(action.0, action: action.1)
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AssistantStyle.secondary)
                }
            }
            content()
        }
    }

    private func agendaTime(_ row: BriefAgendaRow) -> String {
        let time = row.allDay
            ? "All day"
            : "\(row.start.formatted(date: .omitted, time: .shortened)) – \(row.end.formatted(date: .omitted, time: .shortened))"
        let related = row.relatedEntityNames.prefix(2)
        return ([time] + related).joined(separator: " · ")
    }

    private func projectDetail(_ group: BriefProjectGroup) -> String {
        if presenting { return "\(group.todos.count) to-dos · \(group.notes.count) notes" }
        if let first = group.todos.first?.title ?? group.notes.first?.title {
            let more = group.todos.count + group.notes.count - 1
            return more > 0 ? "\(first) · +\(more) more" : first
        }
        return "Nothing open"
    }

    private var overview: String {
        func count(_ n: Int, _ one: String, _ many: String) -> String? {
            n == 0 ? nil : "\(n) \(n == 1 ? one : many)"
        }
        let reminders = brief.overdueReminders.count + brief.dueTodayReminders.count
        let parts = [
            count(brief.agenda.count, "event", "events"),
            count(reminders, "reminder", "reminders"),
            count(brief.openTodos.count, "open to-do", "open to-dos"),
            count(brief.pendingProposalCount, "change to review", "changes to review"),
        ].compactMap { $0 }
        return parts.isEmpty ? "A clear day. Nothing scheduled, nothing due." : parts.joined(separator: " · ")
    }
}

// MARK: - 4. ReminderRowCard

/// One reminder as a row of a grouped list: a check, the title and when, and its menu on hover.
struct ReminderRowCard: View {
    let reminder: AssistantReminder
    let onDone: () -> Void
    let onSnooze: (Int) -> Void
    let onSnoozeTomorrow: () -> Void
    let onDelete: () -> Void

    private var isOverdue: Bool {
        reminder.status.isPending && reminder.effectiveTriggerDate < Date()
    }

    private var completed: Bool { reminder.status == .completed }

    private var detail: String {
        var parts = [Self.friendly(reminder.effectiveTriggerDate)]
        if let rec = reminder.recurrence { parts.append(rec.shortLabel) }
        if reminder.status == .snoozed { parts.append("Snoozed") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        AssistantHoverRow(padding: EdgeInsets(top: 7, leading: 6, bottom: 7, trailing: 8)) { hovering in
            HStack(spacing: 8) {
                AssistantCheck(done: completed, urgent: isOverdue, action: onDone)

                VStack(alignment: .leading, spacing: 1) {
                    Text(reminder.title)
                        .font(AssistantStyle.bodyMedium)
                        .foregroundStyle(completed ? AssistantStyle.tertiary : AssistantStyle.primary)
                        .strikethrough(completed, color: AssistantStyle.tertiary)
                        .lineLimit(1)
                    Text(detail)
                        .font(AssistantStyle.caption.monospacedDigit())
                        .foregroundStyle(isOverdue ? AssistantStyle.accent : AssistantStyle.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if reminder.status.isPending {
                    AssistantIconButton(symbol: "ellipsis", help: "Snooze or delete", size: 26) {
                        AssistantPopUpMenu.show([
                            .item("In 15 Minutes", symbol: "clock") { onSnooze(15) },
                            .item("In 1 Hour", symbol: "clock") { onSnooze(60) },
                            .item("Tomorrow Morning", symbol: "sunrise") { onSnoozeTomorrow() },
                            .separator,
                            .item("Delete", symbol: "trash") { onDelete() },
                        ])
                    }
                    .opacity(hovering ? 1 : 0)
                } else {
                    AssistantIconButton(symbol: "trash", help: "Delete", size: 26, weight: .regular, action: onDelete)
                        .opacity(hovering ? 1 : 0)
                }
            }
        }
    }

    /// "Today, 10:07", "Tomorrow, 09:00", else "Mon, Dec 15, 09:00".
    static func friendly(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "Today, \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "Tomorrow, \(time)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(time)"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day = sameYear
            ? date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
        return "\(day), \(time)"
    }
}

// MARK: - 5. EntityGraphCard

/// A project or person and everything linked to it, as a short page: who or what, then grouped lists.
struct EntityGraphCard: View {
    let graph: EntityGraphSnapshot
    let onOpenNote: (String) -> Void
    let onOpenTodos: () -> Void
    let onSelectEntity: (String) -> Void
    let onCompleteReminder: (String) -> Void
    let onDeleteMemory: (String) -> Void

    private var tint: Color { Color(hex: graph.entity.colorHex ?? graph.entity.kind.defaultColorHex) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                Image(systemName: graph.entity.iconName ?? graph.entity.kind.defaultIcon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(graph.entity.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AssistantStyle.primary)
                        Text(graph.entity.kind.label)
                            .font(AssistantStyle.caption)
                            .foregroundStyle(AssistantStyle.tertiary)
                    }
                    if !graph.entity.summary.isEmpty {
                        Text(graph.entity.summary)
                            .font(AssistantStyle.caption)
                            .foregroundStyle(AssistantStyle.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            if !graph.relatedEntities.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(graph.relatedEntities) { rel in
                            Button { onSelectEntity(rel.id) } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: rel.kind.defaultIcon)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Color(hex: rel.colorHex ?? rel.kind.defaultColorHex))
                                    Text(rel.name)
                                        .font(AssistantStyle.label)
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                                .padding(.horizontal, 10).frame(height: 26)
                                .background(AssistantStyle.surface, in: Capsule())
                                .overlay { Capsule().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
                            }
                            .buttonStyle(PressScaleStyle(pressed: 0.96, hover: 1))
                        }
                    }
                }
            }

            if !graph.memories.isEmpty {
                section("Remembered", count: graph.memories.count) {
                    AssistantGroupList(items: graph.memories, dividerInset: 12) { mem in
                        AssistantHoverRow(padding: EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 8), minHeight: 0) { hovering in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mem.displayTitle)
                                        .font(AssistantStyle.bodyMedium)
                                        .foregroundStyle(AssistantStyle.primary)
                                    Text(mem.content)
                                        .font(AssistantStyle.caption)
                                        .foregroundStyle(AssistantStyle.secondary)
                                        .lineLimit(3)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                AssistantIconButton(symbol: "trash", help: "Forget", size: 24, weight: .regular) { onDeleteMemory(mem.id) }
                                    .opacity(hovering ? 1 : 0)
                            }
                        }
                    }
                }
            }

            if !graph.reminders.isEmpty {
                section("Reminders", count: graph.reminders.count) {
                    AssistantGroupList(items: graph.reminders, dividerInset: 42) { rem in
                        HStack(spacing: 8) {
                            AssistantCheck(done: rem.status == .completed) { onCompleteReminder(rem.id) }
                            Text(rem.title)
                                .font(AssistantStyle.body)
                                .foregroundStyle(rem.status == .completed ? AssistantStyle.tertiary : AssistantStyle.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(ReminderRowCard.friendly(rem.effectiveTriggerDate))
                                .font(AssistantStyle.caption.monospacedDigit())
                                .foregroundStyle(AssistantStyle.secondary)
                        }
                        .padding(.leading, 6).padding(.trailing, 12)
                        .frame(minHeight: 40)
                    }
                }
            }

            if !graph.todos.isEmpty {
                section("To-dos", count: graph.todos.count) {
                    AssistantGroupList(items: graph.todos, dividerInset: 36) { todo in
                        Button(action: onOpenTodos) {
                            HStack(spacing: 10) {
                                Image(systemName: todo.isDone ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.white.opacity(todo.isDone ? 0.6 : 0.32))
                                Text(todo.title)
                                    .font(AssistantStyle.body)
                                    .foregroundStyle(todo.isDone ? AssistantStyle.tertiary : AssistantStyle.primary)
                                    .strikethrough(todo.isDone, color: AssistantStyle.tertiary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(todo.listTitle)
                                    .font(AssistantStyle.caption)
                                    .foregroundStyle(AssistantStyle.tertiary)
                            }
                            .padding(.horizontal, 11)
                            .frame(minHeight: 38)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !graph.notes.isEmpty {
                section("Notes", count: graph.notes.count) {
                    AssistantGroupList(items: graph.notes, dividerInset: 46) { note in
                        Button { onOpenNote(note.id) } label: {
                            HStack(spacing: 10) {
                                AssistantGlyph(symbol: "note.text")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(note.title)
                                        .font(AssistantStyle.bodyMedium)
                                        .foregroundStyle(AssistantStyle.primary)
                                        .lineLimit(1)
                                    Text(note.preview)
                                        .font(AssistantStyle.caption)
                                        .foregroundStyle(AssistantStyle.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: AssistantStyle.rowHeight + 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if graph.memories.isEmpty && graph.reminders.isEmpty && graph.todos.isEmpty && graph.notes.isEmpty {
                Text("Nothing linked to \(graph.entity.name) yet. Mention it while you talk and it will gather here.")
                    .font(AssistantStyle.caption)
                    .foregroundStyle(AssistantStyle.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func section<Content: View>(_ title: String, count: Int, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AssistantSectionHeader(title: title) {
                Text("\(count)")
                    .font(AssistantStyle.caption.monospacedDigit())
                    .foregroundStyle(AssistantStyle.tertiary)
            }
            content()
        }
    }
}

// MARK: - 6. MemorySearchResultsBlock

struct MemorySearchResultsBlock: View {
    let query: String
    let hits: [AssistantSearchHit]
    let onOpenNote: (String) -> Void
    let onOpenTodos: () -> Void
    let onOpenEntity: (String) -> Void

    var body: some View {
        AssistantGroupList(items: hits, dividerInset: 46) { hit in
            Button {
                switch hit.sourceType {
                case .note: onOpenNote(hit.sourceID)
                case .todo, .todoList: onOpenTodos()
                case .entity: onOpenEntity(hit.sourceID)
                default:
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("\(hit.title)\n\(hit.snippet)", forType: .string)
                }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    AssistantGlyph(symbol: symbol(for: hit.sourceType))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(hit.title)
                                .font(AssistantStyle.bodyMedium)
                                .foregroundStyle(AssistantStyle.primary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(([label(for: hit.sourceType)] + hit.entityNames.prefix(1).filter { !hit.title.contains($0) })
                                .filter { !$0.isEmpty }
                                .joined(separator: " · "))
                                .font(AssistantStyle.caption)
                                .foregroundStyle(AssistantStyle.tertiary)
                                .lineLimit(1)
                        }
                        if !hit.snippet.isEmpty {
                            Text(hit.snippet)
                                .font(AssistantStyle.caption)
                                .foregroundStyle(AssistantStyle.secondary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func symbol(for type: NodeRefType) -> String {
        switch type {
        case .entity: "folder"
        case .memory: "bookmark"
        case .reminder: "bell"
        case .note: "note.text"
        case .todo, .todoList: "checklist"
        case .calendarEvent: "calendar"
        case .file: "doc.text"
        }
    }

    private func label(for type: NodeRefType) -> String {
        switch type {
        case .entity: ""
        case .memory: "Memory"
        case .reminder: "Reminder"
        case .note: "Note"
        case .todo: "To-do"
        case .todoList: "List"
        case .calendarEvent: "Event"
        case .file: "File"
        }
    }
}

// MARK: - 7. WebSourcesBlock

struct WebSourcesBlock: View {
    let sources: [AssistantWebSource]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                    Button {
                        if let url = source.url,
                           let scheme = url.scheme?.lowercased(),
                           scheme == "http" || scheme == "https" {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("\(index + 1)")
                                .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(.black)
                                .frame(width: 15, height: 15)
                                .background(.white.opacity(0.7), in: Circle())
                            Text(source.host.isEmpty ? source.title : source.host)
                                .font(AssistantStyle.label)
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1)
                        }
                        .padding(.leading, 5).padding(.trailing, 10).frame(height: 25)
                        .background(AssistantStyle.surface, in: Capsule())
                        .overlay { Capsule().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
                    }
                    .buttonStyle(PressScaleStyle(pressed: 0.96, hover: 1))
                    .help(source.title)
                }
            }
        }
    }
}

// MARK: - 8. ActionConfirmBlock

struct ActionConfirmBlock: View {
    let action: PendingMacAction
    let onRun: () -> Void
    let onCancel: () -> Void

    var body: some View {
        AssistantGroup {
            HStack(spacing: 10) {
                AssistantGlyph(symbol: action.kind.systemImage, tint: action.status == .pending ? AssistantStyle.accent : .white.opacity(0.6), size: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(action.title)
                        .font(AssistantStyle.bodyMedium)
                        .foregroundStyle(AssistantStyle.primary)
                        .lineLimit(1)
                    Text(statusLine)
                        .font(AssistantStyle.caption)
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                switch action.status {
                case .pending:
                    HStack(spacing: 6) {
                        AssistantPillButton(title: "Cancel", height: 26, action: onCancel)
                        AssistantPillButton(title: action.kind.label, kind: .primary, height: 26, action: onRun)
                    }
                case .executed:
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(IslandColor.green)
                        .padding(.trailing, 6)
                case .cancelled:
                    EmptyView()
                case .failed:
                    AssistantPillButton(title: "Retry", height: 26, action: onRun)
                }
            }
            .padding(.leading, 10).padding(.trailing, 8).padding(.vertical, 9)
        }
    }

    private var statusLine: String {
        switch action.status {
        case .pending: action.target
        case .cancelled: "Cancelled"
        case .executed, .failed: action.resultMessage.flatMap { $0.isEmpty ? nil : $0 } ?? action.target
        }
    }

    private var statusColor: Color {
        switch action.status {
        case .failed: IslandColor.red
        case .executed: AssistantStyle.secondary
        default: AssistantStyle.secondary
        }
    }
}

// MARK: - 9. ToolTraceBlock

private struct ToolTraceBlock: View {
    let summary: String
    let steps: [String]
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                    Text(summary)
                        .font(AssistantStyle.caption)
                        .lineLimit(1)
                    if steps.count > 1 {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(AssistantStyle.tertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                ForEach(steps, id: \.self) { step in
                    Text(step)
                        .font(.system(size: 11))
                        .foregroundStyle(AssistantStyle.tertiary)
                        .padding(.leading, 13)
                }
            }
        }
    }
}
