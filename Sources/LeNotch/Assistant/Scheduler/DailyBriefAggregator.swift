import Foundation

/// Deterministically aggregates today's calendar agenda, due/overdue LeNotch reminders, open to-dos,
/// linked project context, pending proposals, and recent memories in <50ms without calling any LLM.
enum DailyBriefAggregator {
    static func build(
        store: AssistantGraphStore,
        agenda: [AgendaItem],
        notes: [NoteItem],
        todoLists: [TodoList],
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws -> DailyBriefSnapshot {
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? now.addingTimeInterval(86_400)

        let activeEntities = try await store.listEntities(includeArchived: false)
        let allReminders = try await store.listReminders(statuses: [.scheduled, .snoozed, .fired], limit: 200)
        let pendingCount = try await store.pendingProposalCount()
        let memories = try await store.listMemories(includeArchived: false, limit: 30)

        // Match agenda items against active entity names and aliases so meetings link to projects/people.
        let briefAgenda: [BriefAgendaRow] = agenda.map { item in
            let normTitle = AssistantEntity.normalize(item.title)
            let matched = activeEntities.filter { entity in
                if !entity.normalizedName.isEmpty && normTitle.contains(entity.normalizedName) { return true }
                return entity.aliases.contains { alias in
                    let normAlias = AssistantEntity.normalize(alias)
                    return !normAlias.isEmpty && normTitle.contains(normAlias)
                }
            }.map(\.name)
            return BriefAgendaRow(
                id: item.id,
                title: item.title,
                start: item.start,
                end: item.end,
                allDay: item.allDay,
                calendar: item.calendar,
                colorHex: item.colorHex,
                relatedEntityNames: matched
            )
        }

        let userReminders = allReminders.filter { $0.kind != .scheduledBrief }
        let overdue = userReminders
            .filter { $0.effectiveTriggerDate < now }
            .sorted { $0.effectiveTriggerDate < $1.effectiveTriggerDate }
        let dueToday = userReminders
            .filter { $0.effectiveTriggerDate >= now && $0.effectiveTriggerDate < dayEnd }
            .sorted { $0.effectiveTriggerDate < $1.effectiveTriggerDate }

        var openTodos: [EntityLinkedTodo] = []
        for list in todoLists {
            for item in list.open {
                openTodos.append(EntityLinkedTodo(
                    id: item.id.uuidString,
                    title: item.title,
                    listTitle: list.title,
                    isDone: false
                ))
            }
        }

        // Build project/area groups that have linked open todos, notes, or memories.
        var projectGroups: [BriefProjectGroup] = []
        let primaryEntities = activeEntities.filter { $0.kind == .project || $0.kind == .area }.prefix(6)
        for entity in primaryEntities {
            if let graph = try await store.entityGraph(nameOrID: entity.id, notes: notes, todoLists: todoLists) {
                let openProjectTodos = graph.todos.filter { !$0.isDone }
                if !openProjectTodos.isEmpty || !graph.notes.isEmpty || !graph.memories.isEmpty {
                    projectGroups.append(BriefProjectGroup(
                        entity: entity,
                        todos: Array(openProjectTodos.prefix(5)),
                        notes: Array(graph.notes.prefix(3)),
                        memories: Array(graph.memories.prefix(3))
                    ))
                }
            }
        }

        let recentMemories = Array(memories.prefix(5))

        return DailyBriefSnapshot(
            date: now,
            agenda: briefAgenda,
            overdueReminders: overdue,
            dueTodayReminders: dueToday,
            openTodos: openTodos,
            projectGroups: projectGroups,
            pendingProposalCount: pendingCount,
            recentMemories: recentMemories,
            aiSummary: nil
        )
    }

    /// Formats a clean Markdown archive for `files/briefs/YYYY-MM-DD.md` (and for feeding into an optional AI summary).
    static func renderMarkdown(_ brief: DailyBriefSnapshot) -> String {
        let dayLabel = brief.date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        var lines: [String] = ["# Daily Brief — \(dayLabel)", ""]

        if let summary = brief.aiSummary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(summary.trimmingCharacters(in: .whitespacesAndNewlines))
            lines.append("")
        }

        lines.append("## Schedule")
        if brief.agenda.isEmpty {
            lines.append("- No calendar events today.")
        } else {
            for row in brief.agenda {
                let time = row.allDay ? "All day" : "\(row.start.formatted(date: .omitted, time: .shortened))–\(row.end.formatted(date: .omitted, time: .shortened))"
                let tags = row.relatedEntityNames.isEmpty ? "" : " [\(row.relatedEntityNames.joined(separator: ", "))]"
                lines.append("- **\(time)** \(row.title)\(tags)")
            }
        }
        lines.append("")

        if !brief.overdueReminders.isEmpty || !brief.dueTodayReminders.isEmpty {
            lines.append("## Reminders")
            for item in brief.overdueReminders {
                lines.append("- [OVERDUE] \(item.title) (due \(item.effectiveTriggerDate.formatted(date: .abbreviated, time: .shortened)))")
            }
            for item in brief.dueTodayReminders {
                lines.append("- \(item.title) at \(item.effectiveTriggerDate.formatted(date: .omitted, time: .shortened))")
            }
            lines.append("")
        }

        if !brief.openTodos.isEmpty {
            lines.append("## Open To-dos (\(brief.openTodos.count))")
            for todo in brief.openTodos.prefix(15) {
                lines.append("- [ ] \(todo.title) _(\(todo.listTitle))_")
            }
            lines.append("")
        }

        if !brief.projectGroups.isEmpty {
            lines.append("## Active Projects")
            for group in brief.projectGroups {
                lines.append("### \(group.entity.name)")
                if !group.entity.summary.isEmpty {
                    lines.append(group.entity.summary)
                }
                for todo in group.todos {
                    lines.append("- [ ] \(todo.title)")
                }
                for note in group.notes {
                    lines.append("- Note: \(note.title)")
                }
                for mem in group.memories {
                    lines.append("- Memory: \(mem.displayTitle)")
                }
                lines.append("")
            }
        }

        if brief.pendingProposalCount > 0 {
            lines.append("_Pending assistant proposals waiting for review: \(brief.pendingProposalCount)_")
        }

        return lines.joined(separator: "\n")
    }
}
