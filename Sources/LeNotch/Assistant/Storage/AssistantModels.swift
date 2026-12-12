import Foundation

// MARK: - Knowledge Graph Nodes

enum EntityKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case project
    case person
    case topic
    case area
    case resource

    var id: String { rawValue }

    var label: String {
        switch self {
        case .project: "Project"
        case .person: "Person"
        case .topic: "Topic"
        case .area: "Area"
        case .resource: "Resource"
        }
    }

    var defaultIcon: String {
        switch self {
        case .project: "folder"
        case .person: "person"
        case .topic: "tag"
        case .area: "square.grid.2x2"
        case .resource: "book"
        }
    }

    /// Strict no-purple / no-pink accent palette.
    var defaultColorHex: String {
        switch self {
        case .project: "#64D2FF"
        case .person: "#30D158"
        case .topic: "#FF9F0A"
        case .area: "#0A84FF"
        case .resource: "#A1A1AA"
        }
    }
}

enum EntityStatus: String, CaseIterable, Codable, Sendable {
    case active
    case archived
}

struct AssistantEntity: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var kind: EntityKind
    var name: String
    var normalizedName: String
    var aliases: [String]
    var summary: String
    var status: EntityStatus
    var colorHex: String?
    var iconName: String?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        kind: EntityKind,
        name: String,
        aliases: [String] = [],
        summary: String = "",
        status: EntityStatus = .active,
        colorHex: String? = nil,
        iconName: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.normalizedName = Self.normalize(name)
        self.aliases = aliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        self.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        self.status = status
        self.colorHex = colorHex
        self.iconName = iconName
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

// MARK: - Memories

enum MemoryKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case fact
    case preference
    case decision
    case thoughtDump = "thought_dump"
    case meetingNote = "meeting_note"
    case webClip = "web_clip"
    case contextNote = "context_note"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fact: "Fact"
        case .preference: "Preference"
        case .decision: "Decision"
        case .thoughtDump: "Thought"
        case .meetingNote: "Meeting"
        case .webClip: "Web Clip"
        case .contextNote: "Context"
        }
    }
}

struct AssistantMemory: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var kind: MemoryKind
    var title: String
    var content: String
    var sourceTurnID: String?
    var importance: Int
    var archived: Bool
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        kind: MemoryKind = .fact,
        title: String = "",
        content: String,
        sourceTurnID: String? = nil,
        importance: Int = 1,
        archived: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceTurnID = sourceTurnID
        self.importance = min(max(importance, 1), 2)
        self.archived = archived
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        let firstLine = content.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? ""
        return firstLine.isEmpty ? "Memory" : String(firstLine.prefix(64))
    }
}

// MARK: - Reminders & Scheduled Jobs

enum ReminderKind: String, CaseIterable, Codable, Sendable {
    case reminder
    case scheduledBrief = "scheduled_brief"
    case scheduledCheckin = "scheduled_checkin"
    case followUp = "follow_up"

    var label: String {
        switch self {
        case .reminder: "Reminder"
        case .scheduledBrief: "Daily Brief"
        case .scheduledCheckin: "Check-in"
        case .followUp: "Follow-up"
        }
    }
}

enum ReminderStatus: String, CaseIterable, Codable, Sendable {
    case scheduled
    case snoozed
    case fired
    case completed
    case dismissed

    var isPending: Bool {
        self == .scheduled || self == .snoozed || self == .fired
    }
}

enum ReminderRecurrence: Codable, Equatable, Sendable {
    case daily
    case weekdays
    case weekly(weekday: Int?)
    case monthly(day: Int?)
    case intervalMinutes(Int)

    private enum CodingKeys: String, CodingKey {
        case type, weekday, day, minutes
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let raw = try? single.decode(String.self) {
            switch raw.lowercased() {
            case "daily": self = .daily; return
            case "weekdays": self = .weekdays; return
            case "weekly": self = .weekly(weekday: nil); return
            case "monthly": self = .monthly(day: nil); return
            default: break
            }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type).lowercased()
        switch type {
        case "daily": self = .daily
        case "weekdays": self = .weekdays
        case "weekly": self = .weekly(weekday: try container.decodeIfPresent(Int.self, forKey: .weekday))
        case "monthly": self = .monthly(day: try container.decodeIfPresent(Int.self, forKey: .day))
        case "interval_minutes":
            let mins = max(1, try container.decode(Int.self, forKey: .minutes))
            self = .intervalMinutes(mins)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown recurrence \(type)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .daily:
            try container.encode("daily", forKey: .type)
        case .weekdays:
            try container.encode("weekdays", forKey: .type)
        case .weekly(let weekday):
            try container.encode("weekly", forKey: .type)
            try container.encodeIfPresent(weekday, forKey: .weekday)
        case .monthly(let day):
            try container.encode("monthly", forKey: .type)
            try container.encodeIfPresent(day, forKey: .day)
        case .intervalMinutes(let minutes):
            try container.encode("interval_minutes", forKey: .type)
            try container.encode(max(1, minutes), forKey: .minutes)
        }
    }

    var shortLabel: String {
        switch self {
        case .daily: "Daily"
        case .weekdays: "Weekdays"
        case .weekly: "Weekly"
        case .monthly: "Monthly"
        case .intervalMinutes(let mins):
            mins >= 60 && mins.isMultiple(of: 60) ? "Every \(mins / 60)h" : "Every \(mins)m"
        }
    }

    /// Computes the next fire date strictly after `reference`, preserving wall-clock time-of-day from `anchor`.
    func nextDate(from anchor: Date, after reference: Date, calendar: Calendar = .current) -> Date {
        let base = max(anchor, reference)
        switch self {
        case .intervalMinutes(let minutes):
            let step = TimeInterval(max(1, minutes) * 60)
            if anchor > reference { return anchor }
            let elapsed = reference.timeIntervalSince(anchor)
            let jumps = floor(elapsed / step) + 1
            return anchor.addingTimeInterval(jumps * step)

        case .daily:
            var next = calendar.date(byAdding: .day, value: 1, to: anchor) ?? anchor.addingTimeInterval(86_400)
            while next <= reference {
                next = calendar.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(86_400)
            }
            return next

        case .weekdays:
            var next = calendar.date(byAdding: .day, value: 1, to: anchor) ?? anchor.addingTimeInterval(86_400)
            while next <= reference || calendar.isDateInWeekend(next) {
                next = calendar.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(86_400)
            }
            return next

        case .weekly(let targetWeekday):
            let anchorComps = calendar.dateComponents([.hour, .minute, .second, .weekday], from: anchor)
            let weekday = targetWeekday ?? anchorComps.weekday ?? 2
            var match = DateComponents()
            match.weekday = min(max(weekday, 1), 7)
            match.hour = anchorComps.hour
            match.minute = anchorComps.minute
            match.second = anchorComps.second
            return calendar.nextDate(after: base, matching: match, matchingPolicy: .nextTime)
                ?? base.addingTimeInterval(7 * 86_400)

        case .monthly(let targetDay):
            let anchorComps = calendar.dateComponents([.day, .hour, .minute, .second], from: anchor)
            var next = calendar.date(byAdding: .month, value: 1, to: anchor) ?? anchor.addingTimeInterval(30 * 86_400)
            if let day = targetDay {
                var comps = calendar.dateComponents([.year, .month], from: next)
                comps.day = min(max(day, 1), 28)
                comps.hour = anchorComps.hour
                comps.minute = anchorComps.minute
                comps.second = anchorComps.second
                if let adjusted = calendar.date(from: comps) { next = adjusted }
            }
            while next <= reference {
                next = calendar.date(byAdding: .month, value: 1, to: next) ?? next.addingTimeInterval(30 * 86_400)
            }
            return next
        }
    }
}

struct AssistantReminder: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var kind: ReminderKind
    var title: String
    var notes: String
    var dueAt: Date
    var recurrence: ReminderRecurrence?
    var status: ReminderStatus
    var snoozedUntil: Date?
    var lastFiredAt: Date?
    var completedAt: Date?
    var jobPayloadJSON: String?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        kind: ReminderKind = .reminder,
        title: String,
        notes: String = "",
        dueAt: Date,
        recurrence: ReminderRecurrence? = nil,
        status: ReminderStatus = .scheduled,
        snoozedUntil: Date? = nil,
        lastFiredAt: Date? = nil,
        completedAt: Date? = nil,
        jobPayloadJSON: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        self.dueAt = dueAt
        self.recurrence = recurrence
        self.status = status
        self.snoozedUntil = snoozedUntil
        self.lastFiredAt = lastFiredAt
        self.completedAt = completedAt
        self.jobPayloadJSON = jobPayloadJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Next wall-clock moment this reminder is eligible to fire.
    var effectiveTriggerDate: Date {
        if status == .snoozed, let snoozedUntil { return snoozedUntil }
        return dueAt
    }
}

// MARK: - Graph Links

enum NodeRefType: String, CaseIterable, Codable, Sendable {
    case entity
    case memory
    case reminder
    case note
    case todo
    case todoList = "todo_list"
    case calendarEvent = "calendar_event"
    case file
}

struct NodeRef: Hashable, Codable, Sendable {
    var type: NodeRefType
    var id: String
}

enum LinkRelation: String, CaseIterable, Codable, Sendable {
    case belongsTo = "belongs_to"
    case mentions
    case relatesTo = "relates_to"
    case derivedFrom = "derived_from"
    case blocks
    case followUpFor = "follow_up_for"
    case references
}

struct AssistantLink: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var fromType: NodeRefType
    var fromID: String
    var toType: NodeRefType
    var toID: String
    var relation: LinkRelation
    var confidence: Double
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        fromType: NodeRefType,
        fromID: String,
        toType: NodeRefType,
        toID: String,
        relation: LinkRelation = .belongsTo,
        confidence: Double = 1.0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fromType = fromType
        self.fromID = fromID
        self.toType = toType
        self.toID = toID
        self.relation = relation
        self.confidence = min(max(confidence, 0), 1)
        self.createdAt = createdAt
    }
}

// MARK: - Proposals (Approval Staging)

enum ProposalActionType: String, CaseIterable, Codable, Sendable {
    case createReminder = "create_reminder"
    case createScheduledJob = "create_scheduled_job"
    case saveMemory = "save_memory"
    case createEntity = "create_entity"
    case updateEntity = "update_entity"
    case linkItems = "link_items"
    case createNote = "create_note"
    case appendNote = "append_note"
    case createTodo = "create_todo"
    case completeTodo = "complete_todo"
    case saveArtifactFile = "save_artifact_file"

    var badgeLabel: String {
        switch self {
        case .createReminder: "Reminder"
        case .createScheduledJob: "Scheduled Job"
        case .saveMemory: "Memory"
        case .createEntity: "New Entity"
        case .updateEntity: "Update Entity"
        case .linkItems: "Link"
        case .createNote: "Note"
        case .appendNote: "Append Note"
        case .createTodo: "To-do"
        case .completeTodo: "Complete To-do"
        case .saveArtifactFile: "File"
        }
    }

    var systemImage: String {
        switch self {
        case .createReminder: "bell"
        case .createScheduledJob: "clock.arrow.2.circlepath"
        case .saveMemory: "bookmark"
        case .createEntity, .updateEntity: "folder"
        case .linkItems: "link"
        case .createNote, .appendNote: "note.text"
        case .createTodo, .completeTodo: "checkmark.circle"
        case .saveArtifactFile: "doc.text"
        }
    }
}

enum ProposalStatus: String, CaseIterable, Codable, Sendable {
    case pending
    case approved
    case dismissed
    case failed
}

struct ProposalPayload: Codable, Equatable, Sendable {
    var title: String?
    var body: String?
    var notes: String?
    var dueAt: Date?
    var recurrence: ReminderRecurrence?
    var reminderKind: ReminderKind?
    var memoryKind: MemoryKind?
    var importance: Int?
    var entityKind: EntityKind?
    var entityName: String?
    var entityID: String?
    var aliases: [String]?
    var summary: String?
    var targetNoteID: String?
    var targetTodoID: String?
    var todoListTitle: String?
    var fromRef: NodeRef?
    var toRef: NodeRef?
    var relation: LinkRelation?
    var fileRelativePath: String?
    var jobQuery: String?
    var linkedEntityNames: [String]?
    var linkedEntityIDs: [String]?
}

struct AssistantProposalBatch: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var turnID: String?
    var rawInput: String
    var summary: String
    var status: ProposalStatus
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        turnID: String? = nil,
        rawInput: String,
        summary: String,
        status: ProposalStatus = .pending,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.turnID = turnID
        self.rawInput = rawInput
        self.summary = summary
        self.status = status
        self.createdAt = createdAt
    }
}

struct AssistantProposal: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var batchID: String
    var actionType: ProposalActionType
    var title: String
    var previewText: String
    var payload: ProposalPayload
    var targetEntityNames: [String]
    var status: ProposalStatus
    var errorText: String?
    var createdAt: Date
    var resolvedAt: Date?

    init(
        id: String = UUID().uuidString,
        batchID: String,
        actionType: ProposalActionType,
        title: String,
        previewText: String,
        payload: ProposalPayload,
        targetEntityNames: [String] = [],
        status: ProposalStatus = .pending,
        errorText: String? = nil,
        createdAt: Date = Date(),
        resolvedAt: Date? = nil
    ) {
        self.id = id
        self.batchID = batchID
        self.actionType = actionType
        self.title = title
        self.previewText = previewText
        self.payload = payload
        self.targetEntityNames = targetEntityNames
        self.status = status
        self.errorText = errorText
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
    }
}

// MARK: - Conversations, Turns & Attachments

enum AttachmentKind: String, Codable, Sendable {
    case selection
    case pointerCrop = "pointer_crop"
    case windowCapture = "window_capture"
    case file

    var label: String {
        switch self {
        case .selection: "Selection"
        case .pointerCrop: "Pointer"
        case .windowCapture: "Window"
        case .file: "File"
        }
    }
}

struct AssistantAttachment: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var turnID: String?
    var kind: AttachmentKind
    var label: String
    var textExcerpt: String
    var blobPath: String?
    var appName: String?
    var windowTitle: String?
    var createdAt: Date
    /// In-memory JPEG bytes for multimodal turns before persistence (excluded from Codable JSON).
    var ephemeralImageData: Data?

    enum CodingKeys: String, CodingKey {
        case id, turnID, kind, label, textExcerpt, blobPath, appName, windowTitle, createdAt
    }

    init(
        id: String = UUID().uuidString,
        turnID: String? = nil,
        kind: AttachmentKind,
        label: String,
        textExcerpt: String = "",
        blobPath: String? = nil,
        appName: String? = nil,
        windowTitle: String? = nil,
        createdAt: Date = Date(),
        ephemeralImageData: Data? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.kind = kind
        self.label = label
        self.textExcerpt = textExcerpt
        self.blobPath = blobPath
        self.appName = appName
        self.windowTitle = windowTitle
        self.createdAt = createdAt
        self.ephemeralImageData = ephemeralImageData
    }
}

struct AssistantConversation: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var createdAt: Date
    var updatedAt: Date

    init(id: String = UUID().uuidString, title: String = "New conversation", createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

struct AssistantTurn: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var conversationID: String
    var role: String
    var transcript: String
    var responseText: String
    var uiBlocks: [AssistantUIBlock]
    var modelID: String
    var provider: String
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        conversationID: String,
        role: String,
        transcript: String,
        responseText: String = "",
        uiBlocks: [AssistantUIBlock] = [],
        modelID: String = "",
        provider: String = "",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.role = role
        self.transcript = transcript
        self.responseText = responseText
        self.uiBlocks = uiBlocks
        self.modelID = modelID
        self.provider = provider
        self.createdAt = createdAt
    }
}

// MARK: - Search, Graph & Daily Brief Snapshots

struct AssistantSearchHit: Identifiable, Codable, Equatable, Sendable {
    var id: String { docID }
    var docID: String
    var sourceType: NodeRefType
    var sourceID: String
    var title: String
    var snippet: String
    var score: Double
    var entityNames: [String]
    var updatedAt: Date
}

struct EntityLinkedNote: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var preview: String
    var updatedAt: Date
}

struct EntityLinkedTodo: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var listTitle: String
    var isDone: Bool
}

struct EntityGraphSnapshot: Identifiable, Codable, Equatable, Sendable {
    var id: String { entity.id }
    var entity: AssistantEntity
    var memories: [AssistantMemory]
    var reminders: [AssistantReminder]
    var notes: [EntityLinkedNote]
    var todos: [EntityLinkedTodo]
    var relatedEntities: [AssistantEntity]
}

struct BriefAgendaRow: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool
    var calendar: String
    var colorHex: String
    var relatedEntityNames: [String]
}

struct BriefProjectGroup: Identifiable, Codable, Equatable, Sendable {
    var id: String { entity.id }
    var entity: AssistantEntity
    var todos: [EntityLinkedTodo]
    var notes: [EntityLinkedNote]
    var memories: [AssistantMemory]
}

struct DailyBriefSnapshot: Codable, Equatable, Sendable {
    var date: Date
    var agenda: [BriefAgendaRow]
    var overdueReminders: [AssistantReminder]
    var dueTodayReminders: [AssistantReminder]
    var openTodos: [EntityLinkedTodo]
    var projectGroups: [BriefProjectGroup]
    var pendingProposalCount: Int
    var recentMemories: [AssistantMemory]
    var aiSummary: String?
}

// MARK: - Tier-2 Safe Mac Actions & UI Blocks

enum MacActionKind: String, Codable, Sendable {
    case openURL = "open_url"
    case openApp = "open_app"
    case revealInFinder = "reveal_in_finder"
    case copyToClipboard = "copy_to_clipboard"
    case startNotchTimer = "start_notch_timer"
    case runShortcut = "run_shortcut"

    var label: String {
        switch self {
        case .openURL: "Open Link"
        case .openApp: "Open App"
        case .revealInFinder: "Reveal in Finder"
        case .copyToClipboard: "Copy to Clipboard"
        case .startNotchTimer: "Start Timer"
        case .runShortcut: "Run Shortcut"
        }
    }

    var systemImage: String {
        switch self {
        case .openURL: "safari"
        case .openApp: "app.badge"
        case .revealInFinder: "folder"
        case .copyToClipboard: "doc.on.doc"
        case .startNotchTimer: "timer"
        case .runShortcut: "square.on.square"
        }
    }
}

enum MacActionStatus: String, Codable, Sendable {
    case pending
    case executed
    case cancelled
    case failed
}

struct PendingMacAction: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var kind: MacActionKind
    var title: String
    var target: String
    var argument: String?
    var status: MacActionStatus
    var resultMessage: String?

    init(
        id: String = UUID().uuidString,
        kind: MacActionKind,
        title: String,
        target: String,
        argument: String? = nil,
        status: MacActionStatus = .pending,
        resultMessage: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.target = target
        self.argument = argument
        self.status = status
        self.resultMessage = resultMessage
    }
}

struct AssistantWebSource: Identifiable, Codable, Equatable, Sendable {
    var id: String { urlString }
    var title: String
    var urlString: String

    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? urlString }

    init(title: String, url: URL) {
        self.title = title
        self.urlString = url.absoluteString
    }

    init?(title: String, urlString: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty else { return nil }
        self.title = title.isEmpty ? host : title
        self.urlString = url.absoluteString
    }
}

enum AssistantUIBlock: Identifiable, Codable, Equatable, Sendable {
    case markdown(id: String, text: String)
    case proposalBatch(id: String, batchID: String)
    case dailyBrief(id: String, brief: DailyBriefSnapshot)
    case reminders(id: String, title: String, reminders: [AssistantReminder])
    case entityGraph(id: String, graph: EntityGraphSnapshot)
    case searchResults(id: String, query: String, hits: [AssistantSearchHit])
    case webSources(id: String, sources: [AssistantWebSource])
    case actionConfirm(id: String, action: PendingMacAction)
    case toolTrace(id: String, summary: String, steps: [String])

    var id: String {
        switch self {
        case .markdown(let id, _),
             .proposalBatch(let id, _),
             .dailyBrief(let id, _),
             .reminders(let id, _, _),
             .entityGraph(let id, _),
             .searchResults(let id, _, _),
             .webSources(let id, _),
             .actionConfirm(let id, _),
             .toolTrace(let id, _, _):
            return id
        }
    }
}
