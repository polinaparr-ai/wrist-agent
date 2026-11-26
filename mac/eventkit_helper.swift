// wa-eventkit: tiny command-line bridge to Calendar and Reminders for the Mac agent.
// Built by install.sh:  swiftc -O eventkit_helper.swift -o ~/.wrist-agent/wa-eventkit (with helper-Info.plist embedded)
//
//   wa-eventkit access        '{}'
//   wa-eventkit events        '{"days_ahead":1,"start_date":"2026-11-27"}'
//   wa-eventkit add-event     '{"title":"Dentist","start":"2026-11-27T15:00","end":"2026-11-27T16:00","calendar":"Home"}'
//   wa-eventkit reminders     '{"list":"Groceries"}'
//   wa-eventkit add-reminder  '{"title":"Call mum","due":"2026-11-27T18:00"}'
// Prints one JSON value; errors are {"error": "..."}.

import EventKit
import Foundation

let store = EKEventStore()

func emit(_ value: Any) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{\"error\":\"encoding failed\"}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(0)
}
func fail(_ message: String) -> Never { emit(["error": message]) }

/// Spins the run loop until `done` is set (needed for EventKit callbacks and permission prompts in a CLI).
func wait(timeout: TimeInterval = 120, _ done: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
}

func access(_ type: EKEntityType) -> Bool {
    var finished = false, granted = false
    let completion: (Bool, Error?) -> Void = { ok, _ in granted = ok; finished = true }
    if #available(macOS 14.0, *) {
        if type == .event { store.requestFullAccessToEvents(completion: completion) }
        else { store.requestFullAccessToReminders(completion: completion) }
    } else {
        store.requestAccess(to: type, completion: completion)
    }
    wait { finished }
    return granted
}

func require(_ type: EKEntityType) {
    if !access(type) {
        let what = type == .event ? "Calendars" : "Reminders"
        fail("No access to \(what). Open System Settings > Privacy & Security > \(what) and allow wa-eventkit.")
    }
}

let localFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .current
    return f
}()

func parseDate(_ value: Any?) -> Date? {
    guard let s = value as? String, !s.isEmpty else { return nil }
    for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
        localFormatter.dateFormat = format
        if let d = localFormatter.date(from: s) { return d }
    }
    return ISO8601DateFormatter().date(from: s)
}

func show(_ date: Date?) -> Any {
    guard let date else { return NSNull() }
    localFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
    return localFormatter.string(from: date)
}

func named(_ name: Any?, in calendars: [EKCalendar]) -> EKCalendar? {
    guard let name = (name as? String)?.lowercased(), !name.isEmpty else { return nil }
    return calendars.first { $0.title.lowercased() == name } ?? calendars.first { $0.title.lowercased().contains(name) }
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail("usage: wa-eventkit <access|events|add-event|reminders|add-reminder> '<json>'") }
let input: [String: Any] = {
    guard args.count >= 3, let data = args[2].data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}()

switch args[1] {
case "access":
    emit(["calendars": access(.event), "reminders": access(.reminder)])

case "events":
    require(.event)
    let cal = Calendar.current
    let start = cal.startOfDay(for: parseDate(input["start_date"]) ?? Date())
    let days = max(0, min((input["days_ahead"] as? Int) ?? 0, 31))
    let end = cal.date(byAdding: .day, value: days + 1, to: start)!
    let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
    let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }.prefix(60).map { e -> [String: Any] in
        ["title": e.title ?? "", "start": show(e.startDate), "end": show(e.endDate), "all_day": e.isAllDay,
         "location": e.location ?? "", "calendar": e.calendar.title]
    }
    emit(["from": show(start), "to": show(end), "events": Array(events)])

case "add-event":
    require(.event)
    guard let title = input["title"] as? String, !title.isEmpty else { fail("Missing title.") }
    guard let start = parseDate(input["start"]) else { fail("Missing or unreadable start time.") }
    let event = EKEvent(eventStore: store)
    event.title = title
    event.startDate = start
    event.endDate = parseDate(input["end"]) ?? start.addingTimeInterval(3600)
    if event.endDate <= start { event.endDate = start.addingTimeInterval(3600) }
    event.location = input["location"] as? String
    event.notes = input["notes"] as? String
    let writable = store.calendars(for: .event).filter { $0.allowsContentModifications }
    guard let target = named(input["calendar"], in: writable) ?? store.defaultCalendarForNewEvents ?? writable.first else {
        fail("No writable calendar found.")
    }
    event.calendar = target
    do { try store.save(event, span: .thisEvent, commit: true) } catch { fail("Could not save event: \(error.localizedDescription)") }
    emit(["added": title, "start": show(event.startDate), "end": show(event.endDate), "calendar": target.title])

case "reminders":
    require(.reminder)
    let lists = store.calendars(for: .reminder)
    let chosen = named(input["list"], in: lists).map { [$0] }
    var found: [EKReminder]? = nil
    store.fetchReminders(matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: chosen)) { found = $0 ?? [] }
    wait { found != nil }
    func due(_ r: EKReminder) -> Date { r.dueDateComponents.flatMap { Calendar.current.date(from: $0) } ?? .distantFuture }
    let sorted = (found ?? []).sorted { due($0) < due($1) }
    emit(["reminders": sorted.prefix(60).map { r -> [String: Any] in
        ["title": r.title ?? "", "due": show(r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }), "list": r.calendar.title]
    }])

case "add-reminder":
    require(.reminder)
    guard let title = input["title"] as? String, !title.isEmpty else { fail("Missing title.") }
    let reminder = EKReminder(eventStore: store)
    reminder.title = title
    let lists = store.calendars(for: .reminder).filter { $0.allowsContentModifications }
    guard let list = named(input["list"], in: lists) ?? store.defaultCalendarForNewReminders() ?? lists.first else {
        fail("No Reminders list found.")
    }
    reminder.calendar = list
    if let due = parseDate(input["due"]) {
        reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
        reminder.addAlarm(EKAlarm(absoluteDate: due))
    }
    do { try store.save(reminder, commit: true) } catch { fail("Could not save reminder: \(error.localizedDescription)") }
    emit(["added": title, "due": show(parseDate(input["due"])), "list": list.title])

default:
    fail("Unknown command \(args[1]).")
}
