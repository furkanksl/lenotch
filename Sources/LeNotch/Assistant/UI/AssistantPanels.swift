import SwiftUI

/// Quiet section label used across the Assistant's panels.
struct AssistantSectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        AssistantSectionHeader(text)
    }
}

/// A centered empty state: a soft glyph, a title and one line of help.
struct AssistantEmptyState: View {
    var symbol: String = "sparkles"
    let title: String
    let hint: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
                .frame(width: 38, height: 38)
                .background(AssistantStyle.surface, in: Circle())
                .overlay { Circle().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
                .padding(.bottom, 2)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AssistantStyle.primary)
            Text(hint)
                .font(.system(size: 12))
                .foregroundStyle(AssistantStyle.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
    }
}

/// A capsule input with a leading glyph, shared by the panels' add and search fields.
private struct PanelField<Trailing: View>: View {
    let symbol: String
    let prompt: String
    @Binding var text: String
    let requestKeyboard: () -> Void
    var onSubmit: () -> Void = {}
    @ViewBuilder var trailing: () -> Trailing

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.42))
                .frame(width: 16)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(AssistantStyle.tertiary))
                .textFieldStyle(.plain)
                .font(AssistantStyle.body)
                .foregroundStyle(AssistantStyle.primary)
                .focused($focused)
                .onTapGesture { requestKeyboard() }
                .onSubmit(onSubmit)
            trailing()
        }
        .padding(.leading, 12).padding(.trailing, 5)
        .frame(height: 34)
        .background(.white.opacity(focused ? 0.085 : 0.06), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(focused ? 0.14 : 0.06), lineWidth: 0.5) }
        .contentShape(Capsule())
        .onTapGesture {
            requestKeyboard()
            focused = true
        }
        .animation(.easeOut(duration: 0.15), value: focused)
    }
}

// MARK: - Today

struct AssistantBriefPanel: View {
    let coordinator: AssistantCoordinator

    var body: some View {
        ScrollView(.vertical) {
            if let brief = coordinator.dailyBrief {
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            } else {
                AssistantEmptyState(symbol: "sun.max", title: "Building your day…", hint: "Calendar, reminders and to-dos")
            }
        }
        .scrollIndicators(.never)
        .task { await coordinator.refreshDailyBrief() }
    }
}

// MARK: - Reminders

struct AssistantRemindersPanel: View {
    let coordinator: AssistantCoordinator
    let requestKeyboard: () -> Void

    @State private var title = ""
    @State private var due = Date().addingTimeInterval(3600)
    @State private var recurrence = "none"
    @Environment(\.islandMotion) private var motion

    private var drafting: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let pending = coordinator.reminders.filter { $0.status.isPending }
        let completed = Array(coordinator.reminders.filter { $0.status == .completed }.prefix(10))

        VStack(alignment: .leading, spacing: 12) {
            quickAdd

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if pending.isEmpty && completed.isEmpty {
                        AssistantEmptyState(symbol: "bell", title: "Nothing scheduled", hint: "Tap the orb and say “Remind me to…”")
                    } else {
                        if !pending.isEmpty {
                            AssistantGroupList(items: pending, dividerInset: 40) { row($0) }
                        }
                        if !completed.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                AssistantSectionHeader("Done")
                                AssistantGroupList(items: completed, dividerInset: 40) { row($0) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
        }
        .task { await coordinator.refreshReminders() }
    }

    private var quickAdd: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelField(symbol: "plus", prompt: "Add a reminder", text: $title, requestKeyboard: {
                requestKeyboard()
                if !drafting { due = Date().addingTimeInterval(3600) }
            }, onSubmit: add) {
                if drafting {
                    AssistantPillButton(title: "Add", kind: .primary, height: 24, action: add)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }

            if drafting {
                HStack(spacing: 8) {
                    DatePicker("", selection: $due, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                        .datePickerStyle(.compact)
                        .controlSize(.small)
                    Picker("", selection: $recurrence) {
                        Text("Once").tag("none")
                        Text("Daily").tag("daily")
                        Text("Weekdays").tag("weekdays")
                        Text("Weekly").tag("weekly")
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.leading, 12)
                .transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.18)), value: drafting)
    }

    private func row(_ reminder: AssistantReminder) -> some View {
        ReminderRowCard(
            reminder: reminder,
            onDone: { coordinator.completeReminder(reminder.id) },
            onSnooze: { coordinator.snoozeReminder(reminder.id, minutes: $0) },
            onSnoozeTomorrow: { coordinator.snoozeReminderTomorrow(reminder.id) },
            onDelete: { coordinator.deleteReminder(reminder.id) }
        )
    }

    private func add() {
        guard drafting else { return }
        let rec: ReminderRecurrence? = switch recurrence {
        case "daily": .daily
        case "weekdays": .weekdays
        case "weekly": .weekly(weekday: nil)
        default: nil
        }
        coordinator.createQuickReminder(title: title, dueAt: due, recurrence: rec)
        title = ""
        recurrence = "none"
    }
}

// MARK: - Memory

struct AssistantMemoryPanel: View {
    let coordinator: AssistantCoordinator
    let requestKeyboard: () -> Void

    @State private var showsNewEntity = false
    @State private var newEntityName = ""
    @State private var newEntityKind: EntityKind = .project
    @Environment(\.islandMotion) private var motion

    private var searching: Bool {
        !coordinator.memorySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            searchRow

            if showsNewEntity && coordinator.selectedEntityGraph == nil {
                newEntityRow
                    .transition(.opacity.combined(with: .offset(y: -4)))
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if searching {
                        if coordinator.memorySearchHits.isEmpty {
                            AssistantEmptyState(symbol: "magnifyingglass", title: "No matches", hint: "Try a project, person or topic")
                        } else {
                            MemorySearchResultsBlock(
                                query: coordinator.memorySearchQuery,
                                hits: coordinator.memorySearchHits,
                                onOpenNote: { id in coordinator.onOpenNotes?(UUID(uuidString: id)) },
                                onOpenTodos: { coordinator.onOpenTodo?() },
                                onOpenEntity: { id in
                                    coordinator.memorySearchQuery = ""
                                    coordinator.openEntityGraph(id: id)
                                }
                            )
                        }
                    } else if let graph = coordinator.selectedEntityGraph {
                        EntityGraphCard(
                            graph: graph,
                            onOpenNote: { id in coordinator.onOpenNotes?(UUID(uuidString: id)) },
                            onOpenTodos: { coordinator.onOpenTodo?() },
                            onSelectEntity: { id in coordinator.openEntityGraph(id: id) },
                            onCompleteReminder: { coordinator.completeReminder($0) },
                            onDeleteMemory: { coordinator.deleteMemory($0) }
                        )
                    } else {
                        browse
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.18)), value: showsNewEntity)
        .task { await coordinator.refreshMemoryBrowser() }
    }

    private var searchRow: some View {
        HStack(spacing: 6) {
            if coordinator.selectedEntityGraph != nil && !searching {
                AssistantIconButton(symbol: "chevron.left", help: "All projects and memories", size: 34) {
                    coordinator.closeEntityGraph()
                }
            }

            PanelField(
                symbol: "magnifyingglass",
                prompt: "Search everything",
                text: Binding(get: { coordinator.memorySearchQuery }, set: { coordinator.memorySearchQuery = $0 }),
                requestKeyboard: requestKeyboard
            ) {
                if searching {
                    AssistantIconButton(symbol: "xmark", help: "Clear", size: 24, weight: .bold) {
                        coordinator.memorySearchQuery = ""
                    }
                }
            }

            if coordinator.selectedEntityGraph == nil {
                Button {
                    showsNewEntity.toggle()
                    if showsNewEntity { requestKeyboard() }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .rotationEffect(.degrees(showsNewEntity ? 45 : 0))
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.06), in: Circle())
                        .overlay { Circle().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle(pressed: 0.92, hover: 1.04))
                .help(showsNewEntity ? "Cancel" : "New project or person")
                .animation(.easeOut(duration: 0.18), value: showsNewEntity)
            }
        }
    }

    private var newEntityRow: some View {
        HStack(spacing: 8) {
            Picker("", selection: $newEntityKind) {
                ForEach(EntityKind.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()

            TextField("", text: $newEntityName, prompt: Text("Name").foregroundStyle(AssistantStyle.tertiary))
                .textFieldStyle(.plain)
                .font(AssistantStyle.body)
                .onTapGesture { requestKeyboard() }
                .onSubmit(createEntity)

            AssistantPillButton(title: "Create", kind: .primary, height: 24, action: createEntity)
                .disabled(newEntityName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(newEntityName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
        }
        .padding(.leading, 8).padding(.trailing, 6)
        .frame(height: 38)
        .background(AssistantStyle.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(AssistantStyle.hairline, lineWidth: 0.5)
        }
    }

    @ViewBuilder private var browse: some View {
        if coordinator.entities.isEmpty && coordinator.memories.isEmpty {
            AssistantEmptyState(symbol: "brain", title: "Nothing remembered yet", hint: "Say “Remember that…” and approve it")
        }

        if !coordinator.entities.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                AssistantSectionHeader("Projects & people")
                AssistantGroupList(items: coordinator.entities, dividerInset: 46) { entity in
                    Button { coordinator.openEntityGraph(id: entity.id) } label: {
                        HStack(spacing: 10) {
                            AssistantGlyph(symbol: entity.iconName ?? entity.kind.defaultIcon,
                                           tint: Color(hex: entity.colorHex ?? entity.kind.defaultColorHex))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entity.name)
                                    .font(AssistantStyle.bodyMedium)
                                    .foregroundStyle(AssistantStyle.primary)
                                    .lineLimit(1)
                                Text(entity.summary.isEmpty ? entity.kind.label : entity.summary)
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
                        .frame(minHeight: AssistantStyle.rowHeight + 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Delete \(entity.name)", role: .destructive) { coordinator.deleteEntity(entity.id) }
                    }
                }
            }
        }

        if !coordinator.memories.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                AssistantSectionHeader("Remembered")
                AssistantGroupList(items: Array(coordinator.memories.prefix(20)), dividerInset: 12) { memory in
                    AssistantHoverRow(padding: EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 8), minHeight: 0) { hovering in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(memory.displayTitle)
                                    .font(AssistantStyle.bodyMedium)
                                    .foregroundStyle(AssistantStyle.primary)
                                    .lineLimit(1)
                                Text(memory.content)
                                    .font(AssistantStyle.caption)
                                    .foregroundStyle(AssistantStyle.secondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            AssistantIconButton(symbol: "trash", help: "Forget", size: 24, weight: .regular) {
                                coordinator.deleteMemory(memory.id)
                            }
                            .opacity(hovering ? 1 : 0)
                        }
                    }
                    .contextMenu {
                        Button("Forget", role: .destructive) { coordinator.deleteMemory(memory.id) }
                    }
                }
            }
        }
    }

    private func createEntity() {
        let name = newEntityName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        coordinator.createQuickEntity(kind: newEntityKind, name: name)
        newEntityName = ""
        showsNewEntity = false
    }
}
