import AppKit
import Foundation
import Observation
import OSLog

/// Lightweight `@MainActor` in-app reminder and autonomous job scheduler backed by SQLite `reminders`.
/// Arms a single next-due timer (no wasteful 1-second polling) and catches up reliably on wake, unlock, and day change.
@MainActor @Observable
final class AssistantScheduler {
    static let systemDailyBriefID = "system-daily-brief"
    private static let log = Logger(subsystem: "com.lenotch.app", category: "assistant-scheduler")

    private(set) var nextDueReminder: AssistantReminder?
    private(set) var dueCount: Int = 0
    private(set) var isRunning = false

    @ObservationIgnored var onReminderFired: ((AssistantReminder) -> Void)?
    @ObservationIgnored var onScheduledBriefDue: ((AssistantReminder) async -> Void)?
    @ObservationIgnored var onRemindersChanged: (() -> Void)?
    @ObservationIgnored var isSystemLocked: () -> Bool = { false }

    @ObservationIgnored private let store: AssistantGraphStore
    @ObservationIgnored private let preferences: AssistantPreferences
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWhileLocked: [AssistantReminder] = []

    init(
        store: AssistantGraphStore,
        preferences: AssistantPreferences = .shared,
        now: @escaping () -> Date = { Date() },
        calendar: Calendar = .current
    ) {
        self.store = store
        self.preferences = preferences
        self.now = now
        self.calendar = calendar
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        let ws = NSWorkspace.shared.notificationCenter
        let dn = DistributedNotificationCenter.default()
        observe(ws, NSWorkspace.didWakeNotification) { $0.handleSystemWakeOrUnlock() }
        observe(NotificationCenter.default, .NSCalendarDayChanged) { $0.handleSystemWakeOrUnlock() }
        observe(dn, Notification.Name("com.apple.screenIsUnlocked")) { $0.handleSystemWakeOrUnlock() }

        preferences.onSchedulePreferenceChange = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.syncDailyBriefSchedule()
                await self?.checkAndReschedule()
            }
        }

        Task { @MainActor [weak self] in
            await self?.syncDailyBriefSchedule()
            await self?.checkAndReschedule()
        }
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        refreshTask?.cancel()
        refreshTask = nil
        for (center, token) in observers {
            center.removeObserver(token)
        }
        observers.removeAll()
        pendingWhileLocked.removeAll()
    }

    /// Synchronizes the built-in Daily Brief job with `AssistantPreferences`.
    func syncDailyBriefSchedule() async {
        let currentNow = now()
        if !preferences.dailyBriefEnabled {
            try? await store.deleteReminder(id: Self.systemDailyBriefID)
            return
        }
        var comps = calendar.dateComponents([.year, .month, .day], from: currentNow)
        comps.hour = preferences.dailyBriefHour
        comps.minute = preferences.dailyBriefMinute
        comps.second = 0
        let todayTarget = calendar.date(from: comps) ?? currentNow

        if var existing = try? await store.reminder(id: Self.systemDailyBriefID) {
            let existingComps = calendar.dateComponents([.hour, .minute], from: existing.dueAt)
            if existingComps.hour != preferences.dailyBriefHour || existingComps.minute != preferences.dailyBriefMinute {
                existing.dueAt = todayTarget > currentNow
                    ? todayTarget
                    : (calendar.date(byAdding: .day, value: 1, to: todayTarget) ?? todayTarget.addingTimeInterval(86_400))
                existing.status = .scheduled
                existing.snoozedUntil = nil
                existing.updatedAt = currentNow
                _ = try? await store.saveReminder(existing)
            }
        } else {
            let firstDue = todayTarget > currentNow
                ? todayTarget
                : (calendar.date(byAdding: .day, value: 1, to: todayTarget) ?? todayTarget.addingTimeInterval(86_400))
            let job = AssistantReminder(
                id: Self.systemDailyBriefID,
                kind: .scheduledBrief,
                title: "Daily Brief",
                notes: "Overview of today's agenda, reminders, tasks, and linked notes.",
                dueAt: firstDue,
                recurrence: .daily,
                status: .scheduled,
                createdAt: currentNow,
                updatedAt: currentNow
            )
            _ = try? await store.saveReminder(job)
        }
    }

    /// Re-evaluates all due reminders, fires any that are ready (or defers while locked), and arms a single timer for the next due item.
    func checkAndReschedule() async {
        timer?.invalidate()
        timer = nil

        let currentNow = now()
        guard let active = try? await store.listReminders(statuses: [.scheduled, .snoozed, .fired], limit: 200) else {
            return
        }

        let overdueOrFired = active.filter { $0.kind != .scheduledBrief && ($0.status == .fired || $0.effectiveTriggerDate <= currentNow) }
        dueCount = overdueOrFired.count

        let eligible = active
            .filter { $0.status == .scheduled || $0.status == .snoozed }
            .sorted { $0.effectiveTriggerDate < $1.effectiveTriggerDate }

        var firedAny = false
        for var item in eligible where item.effectiveTriggerDate <= currentNow {
            if isSystemLocked() {
                if !pendingWhileLocked.contains(where: { $0.id == item.id }) {
                    pendingWhileLocked.append(item)
                }
                continue
            }

            if item.kind == .scheduledBrief {
                let nextFire = (item.recurrence ?? .daily).nextDate(from: item.dueAt, after: currentNow, calendar: calendar)
                item.lastFiredAt = currentNow
                item.dueAt = nextFire
                item.status = .scheduled
                item.snoozedUntil = nil
                item.updatedAt = currentNow
                _ = try? await store.saveReminder(item)
                firedAny = true
                await onScheduledBriefDue?(item)
            } else {
                item.lastFiredAt = currentNow
                item.status = .fired
                item.snoozedUntil = nil
                item.updatedAt = currentNow
                _ = try? await store.saveReminder(item)
                firedAny = true
                Self.log.notice("assistant reminder fired: \(item.id, privacy: .public)")
                onReminderFired?(item)
            }
        }

        // Re-query the next upcoming scheduled/snoozed reminder after any updates above.
        if let upcoming = try? await store.listReminders(statuses: [.scheduled, .snoozed], limit: 50) {
            let sorted = upcoming.sorted { $0.effectiveTriggerDate < $1.effectiveTriggerDate }
            nextDueReminder = sorted.first
            if let next = sorted.first, isRunning {
                let delay = max(1.0, next.effectiveTriggerDate.timeIntervalSince(now()))
                armTimer(after: delay)
            }
            let allActive = (try? await store.listReminders(statuses: [.scheduled, .snoozed, .fired], limit: 200)) ?? []
            dueCount = allActive.filter { $0.kind != .scheduledBrief && ($0.status == .fired || $0.effectiveTriggerDate <= now()) }.count
        }

        if firedAny {
            onRemindersChanged?()
        }
    }

    func rescheduleSoon() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            await self?.checkAndReschedule()
        }
    }

    // MARK: - User Actions on Reminders

    func complete(reminderID: String) async {
        guard var item = try? await store.reminder(id: reminderID) else { return }
        let currentNow = now()
        if let recurrence = item.recurrence {
            item.dueAt = recurrence.nextDate(from: item.dueAt, after: currentNow, calendar: calendar)
            item.status = .scheduled
            item.snoozedUntil = nil
            item.completedAt = currentNow
            item.updatedAt = currentNow
        } else {
            item.status = .completed
            item.snoozedUntil = nil
            item.completedAt = currentNow
            item.updatedAt = currentNow
        }
        _ = try? await store.saveReminder(item)
        onRemindersChanged?()
        await checkAndReschedule()
    }

    func snooze(reminderID: String, minutes: Int) async {
        guard var item = try? await store.reminder(id: reminderID) else { return }
        let currentNow = now()
        let target = currentNow.addingTimeInterval(TimeInterval(max(1, minutes) * 60))
        item.status = .snoozed
        item.snoozedUntil = target
        item.updatedAt = currentNow
        _ = try? await store.saveReminder(item)
        onRemindersChanged?()
        await checkAndReschedule()
    }

    func snoozeUntilTomorrowMorning(reminderID: String, hour: Int = 9) async {
        guard var item = try? await store.reminder(id: reminderID) else { return }
        let currentNow = now()
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: currentNow))
            ?? currentNow.addingTimeInterval(86_400)
        var comps = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        comps.hour = hour
        comps.minute = 0
        comps.second = 0
        let target = calendar.date(from: comps) ?? tomorrow.addingTimeInterval(TimeInterval(hour * 3600))
        item.status = .snoozed
        item.snoozedUntil = target
        item.updatedAt = currentNow
        _ = try? await store.saveReminder(item)
        onRemindersChanged?()
        await checkAndReschedule()
    }

    func dismiss(reminderID: String) async {
        guard var item = try? await store.reminder(id: reminderID) else { return }
        let currentNow = now()
        if let recurrence = item.recurrence {
            item.dueAt = recurrence.nextDate(from: item.dueAt, after: currentNow, calendar: calendar)
            item.status = .scheduled
            item.snoozedUntil = nil
            item.updatedAt = currentNow
        } else {
            item.status = .dismissed
            item.snoozedUntil = nil
            item.updatedAt = currentNow
        }
        _ = try? await store.saveReminder(item)
        onRemindersChanged?()
        await checkAndReschedule()
    }

    func handleSystemWakeOrUnlock() {
        pendingWhileLocked.removeAll()
        rescheduleSoon()
    }

    // MARK: - Timer Plumbing

    private func armTimer(after delay: TimeInterval) {
        timer?.invalidate()
        // Cap long timers at 6 hours so system clock adjustments or DST changes self-heal cleanly.
        let clamped = min(max(delay, 1.0), 6 * 3600)
        let t = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rescheduleSoon()
            }
        }
        t.tolerance = 1.0
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ body: @escaping @MainActor (AssistantScheduler) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { body(self) }
            }
        }
        observers.append((center, token))
    }
}
