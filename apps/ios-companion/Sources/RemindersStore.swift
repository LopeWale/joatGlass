import Foundation
import EventKit

struct ReminderRecord: Equatable, Identifiable {
    var id: String
    var title: String
    var listTitle: String
    var dueDate: Date?
    var dueComponents: DateComponents?
    var hasTime: Bool
    var isCompleted: Bool
    var isRecurring: Bool
    var notes: String?
    var creationDate: Date?
}

protocol ReminderBackend: AnyObject {
    var authorized: Bool { get }
    var isDeniedOrRestricted: Bool { get }
    func requestAccess() async -> Bool
    func defaultListTitle() -> String
    func availableListTitles() -> [String]
    func incompleteRecords() async -> [ReminderRecord]
    func record(withIdentifier id: String) -> ReminderRecord?
    func createRecord(title: String, due: DateComponents?, listTitle: String?, notes: String?) throws -> ReminderRecord
    func completeRecord(id: String) throws -> ReminderRecord?
    func updateRecord(id: String, title: String?, due: DateComponents??) throws -> ReminderRecord?
    func deleteRecord(id: String) throws
}

final class EventKitReminderBackend: ReminderBackend {
    let store: EKEventStore

    init(store: EKEventStore) {
        self.store = store
    }

    var authorized: Bool {
        EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
    }

    var isDeniedOrRestricted: Bool {
        Bundle.main.bundleIdentifier != nil
            && [.denied, .restricted].contains(EKEventStore.authorizationStatus(for: .reminder))
    }

    func requestAccess() async -> Bool {
        if !authorized {
            do { _ = try await store.requestFullAccessToReminders() }
            catch { Log.add("reminders access error: \(error)") }
            if authorized { store.reset() }
        }
        Log.add("reminders access: \(authorized ? "full" : "not granted (\(EKEventStore.authorizationStatus(for: .reminder).rawValue))")")
        return authorized
    }

    func defaultListTitle() -> String {
        guard authorized else { return "Reminders" }
        return store.defaultCalendarForNewReminders()?.title ?? "Reminders"
    }

    func availableListTitles() -> [String] {
        guard authorized else { return [] }
        return store.calendars(for: .reminder).map(\.title)
    }

    private func resolveCalendar(named rawName: String?) -> EKCalendar? {
        if let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let calendars = store.calendars(for: .reminder)
            if let exact = calendars.first(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = calendars.first(where: { $0.title.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
        }
        return store.defaultCalendarForNewReminders()
    }

    static func makeRecord(_ r: EKReminder) -> ReminderRecord {
        ReminderRecord(
            id: r.calendarItemIdentifier,
            title: r.title ?? "Reminder",
            listTitle: r.calendar?.title ?? "Reminders",
            dueDate: r.dueDate,
            dueComponents: r.dueDateComponents,
            hasTime: r.dueDateComponents?.hour != nil,
            isCompleted: r.isCompleted,
            isRecurring: r.hasRecurrenceRules,
            notes: r.notes,
            creationDate: r.creationDate
        )
    }

    func incompleteRecords() async -> [ReminderRecord] {
        guard authorized else { return [] }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let found: [EKReminder] = await withCheckedContinuation { c in
            store.fetchReminders(matching: predicate) { c.resume(returning: $0 ?? []) }
        }
        return found.map(Self.makeRecord).sorted { a, b in
            switch (a.dueDate, b.dueDate) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return (a.creationDate ?? .distantPast) < (b.creationDate ?? .distantPast)
            }
        }
    }

    func record(withIdentifier id: String) -> ReminderRecord? {
        guard authorized, let r = store.calendarItem(withIdentifier: id) as? EKReminder else { return nil }
        return Self.makeRecord(r)
    }

    func createRecord(title: String, due: DateComponents?, listTitle: String?, notes: String?) throws -> ReminderRecord {
        guard authorized else {
            throw NSError(domain: "JOATReminders", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Reminders access not granted"])
        }
        guard let list = resolveCalendar(named: listTitle) else {
            throw NSError(domain: "JOATReminders", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No default Reminders list on this phone"])
        }
        let r = EKReminder(eventStore: store)
        r.calendar = list
        r.title = title
        r.notes = notes
        if let due {
            r.dueDateComponents = due
            if due.hour != nil, let date = Calendar.current.date(from: due) {
                r.addAlarm(EKAlarm(absoluteDate: date))
            }
        }
        try store.save(r, commit: true)
        Log.add("reminder created in '\(list.title)': \(title) due=\(RemindersStore.describe(due))")
        return Self.makeRecord(r)
    }

    func completeRecord(id: String) throws -> ReminderRecord? {
        guard authorized, let r = store.calendarItem(withIdentifier: id) as? EKReminder else { return nil }
        r.isCompleted = true
        try store.save(r, commit: true)
        Log.add("reminder completed: \(r.title ?? "")")
        if let refreshed = store.calendarItem(withIdentifier: id) as? EKReminder {
            return Self.makeRecord(refreshed)
        }
        return Self.makeRecord(r)
    }

    func updateRecord(id: String, title: String?, due: DateComponents??) throws -> ReminderRecord? {
        guard authorized, let r = store.calendarItem(withIdentifier: id) as? EKReminder else { return nil }
        if let title {
            r.title = title
        }
        if let dueUpdate = due {
            if let existingAlarms = r.alarms {
                for a in existingAlarms { r.removeAlarm(a) }
            }
            r.dueDateComponents = dueUpdate
            if let comps = dueUpdate, comps.hour != nil, let date = Calendar.current.date(from: comps) {
                r.addAlarm(EKAlarm(absoluteDate: date))
            }
        }
        try store.save(r, commit: true)
        Log.add("reminder updated: \(r.title ?? "")")
        if let refreshed = store.calendarItem(withIdentifier: id) as? EKReminder {
            return Self.makeRecord(refreshed)
        }
        return Self.makeRecord(r)
    }

    func deleteRecord(id: String) throws {
        guard authorized, let r = store.calendarItem(withIdentifier: id) as? EKReminder else {
            throw NSError(domain: "JOATReminders", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "Reminder not found"])
        }
        let title = r.title ?? ""
        try store.remove(r, commit: true)
        Log.add("reminder deleted: \(title)")
    }
}

/// Apple Reminders on the phone, through EventKit (`EventKitReminderBackend`)
/// or an injected `ReminderBackend` in tests.
final class RemindersStore {
    let store = EKEventStore()
    var backend: ReminderBackend

    init(backend: ReminderBackend? = nil) {
        if let backend {
            self.backend = backend
        } else {
            self.backend = EventKitReminderBackend(store: store)
        }
    }

    var authorized: Bool { backend.authorized }
    var isDeniedOrRestricted: Bool { backend.isDeniedOrRestricted }
    static var status: EKAuthorizationStatus { EKEventStore.authorizationStatus(for: .reminder) }

    @discardableResult
    func requestAccess() async -> Bool {
        await backend.requestAccess()
    }

    func defaultListTitle() -> String { backend.defaultListTitle() }
    func availableListTitles() -> [String] { backend.availableListTitles() }
    func incompleteRecords() async -> [ReminderRecord] { await backend.incompleteRecords() }
    func record(withIdentifier id: String) -> ReminderRecord? { backend.record(withIdentifier: id) }

    func createRecord(title: String, due: DateComponents?, listTitle: String? = nil, notes: String? = nil) throws -> ReminderRecord {
        try backend.createRecord(title: title, due: due, listTitle: listTitle, notes: notes)
    }

    func completeRecord(id: String) throws -> ReminderRecord? {
        try backend.completeRecord(id: id)
    }

    func updateRecord(id: String, title: String? = nil, due: DateComponents?? = nil) throws -> ReminderRecord? {
        try backend.updateRecord(id: id, title: title, due: due)
    }

    func deleteRecord(id: String) throws {
        try backend.deleteRecord(id: id)
    }

    // MARK: - Legacy EventKit helpers used by CalendarAgenda

    func incomplete() async -> [EKReminder] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let found: [EKReminder] = await withCheckedContinuation { c in
            store.fetchReminders(matching: predicate) { c.resume(returning: $0 ?? []) }
        }
        return found.sorted { a, b in
            switch (a.dueDate, b.dueDate) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return (a.creationDate ?? .distantPast) < (b.creationDate ?? .distantPast)
            }
        }
    }

    func incomplete(dueFrom start: Date, until end: Date) async -> [EKReminder] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: start, ending: end, calendars: nil)
        return await withCheckedContinuation { c in
            store.fetchReminders(matching: predicate) { c.resume(returning: $0 ?? []) }
        }
    }

    static func describe(_ due: DateComponents?) -> String {
        guard let due, let date = Calendar.current.date(from: due) else { return "none" }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = due.hour == nil ? .none : .short
        return f.string(from: date)
    }
}

extension EKReminder {
    /// The due moment, resolved in the components' own time zone. Reminders
    /// hands back components without a calendar, so `.date` alone is nil.
    var dueDate: Date? { dueDateComponents.flatMap { Calendar.current.date(from: $0) } }
}
