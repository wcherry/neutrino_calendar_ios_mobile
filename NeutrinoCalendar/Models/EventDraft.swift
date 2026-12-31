import Foundation

// MARK: - Requests

/// `CreateEventRequest` in `neutrino/src/calendar/events/dto.rs`.
struct CreateEventRequest: Encodable, Equatable {
    let title: String
    let description: String?
    let startTime: String
    let endTime: String
    let allDay: Bool
    let location: String?
    let recurrenceRule: String?
    let attendees: [String]
    let timezone: String?
    /// Absent, the default calendar.
    var calendarId: String? = nil
    /// Absent, busy.
    var availability: EventAvailability? = nil
    /// Invite the guests. Absent, they are only a list, and nobody is told anything.
    var inviteGuests: Bool? = nil
}

/// `UpdateEventRequest`: every field optional, and an absent one is left alone.
///
/// The server cannot store NULL through an update, only a value, so a field being emptied is
/// sent as `""`: the app reads an empty location, note or rule as none, as the server's own
/// readers do. (The web sends `null` there, which the server ignores, so on the web a cleared
/// field quietly keeps its old value.)
struct UpdateEventRequest: Encodable, Equatable {
    var title: String?
    var description: String?
    var startTime: String?
    var endTime: String?
    var allDay: Bool?
    var location: String?
    var recurrenceRule: String?
    var attendees: [String]?
    var timezone: String?
    /// Moves the event, a series with its exceptions. One occurrence can't move on its own.
    var calendarId: String?
    var availability: EventAvailability?
    /// Invite guests who have not been. Not for one occurrence.
    var inviteGuests: Bool?
}

// MARK: - EventDraft

/// The event form's state, and the requests it turns into. Kept out of the view so what gets
/// sent is testable in a fixed zone.
struct EventDraft: Equatable {
    var title = ""
    var location = ""
    var notes = ""
    var allDay = false
    /// For a timed event, the instants; for an all-day one, any time on the first and last days,
    /// read as dates in `timeZone`.
    var start: Date
    var end: Date
    /// The zone the start and end are entered in, and stored as the event's `timezone`.
    var timeZone: TimeZone
    var repeatOption: RepeatOption = .never
    var attendees: [String] = []
    /// The calendar it goes in. Nil for a new event means the default calendar.
    var calendarId: String?
    var availability: EventAvailability = .busy
    /// Guests already invited, in lower case.
    private(set) var invited: Set<String> = []
    /// Guests typed into this form, in lower case.
    private var typed: Set<String> = []
    /// Whether to invite, once the user has said; see `inviteGuests`.
    private var inviteChoice: Bool?

    /// An hour, the length a new event gets, as on the web.
    static let defaultLength: TimeInterval = 60 * 60

    /// A new event on `day`: at the top of the next hour when `day` is today, at 09:00 otherwise.
    init(newOn day: Date, now: Date = Date(), calendar: Calendar = .current) {
        let start: Date
        if calendar.isDate(day, inSameDayAs: now),
           let next = calendar.nextDate(after: now, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) {
            start = next
        } else {
            start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
        }
        self.start = start
        self.end = start.addingTimeInterval(Self.defaultLength)
        self.timeZone = calendar.timeZone
    }

    /// A new event from Siri or Shortcuts, which give a start and perhaps an end: an hour long
    /// when no end is given, or the one day for an all-day event.
    init(title: String, start: Date, end: Date?, allDay: Bool, location: String?,
         calendar: Calendar = .current) {
        self.title = title
        self.location = location ?? ""
        self.allDay = allDay
        self.start = start
        self.end = end ?? (allDay ? start : start.addingTimeInterval(Self.defaultLength))
        self.timeZone = calendar.timeZone
    }

    /// The form for editing `event`: the whole series for a repeating one, so its own start is
    /// shown, not the tapped occurrence's. Saving an occurrence's date as the start would move
    /// the series there and drop every occurrence before it.
    init(editing event: CalendarEvent, calendar: Calendar = .current) {
        title = event.title
        location = event.location ?? ""
        notes = event.description ?? ""
        allDay = event.allDay
        timeZone = event.timezone.flatMap(TimeZone.init(identifier:)) ?? calendar.timeZone
        if event.allDay {
            // An all-day event is dates: its first and last day, as local midnights.
            var local = calendar
            local.timeZone = timeZone
            let range = EventDayRange(start: event.start, end: event.end, allDay: true, calendar: local)
            start = range.first
            end = range.last
        } else {
            start = event.start
            end = event.end
        }
        repeatOption = RepeatOption(rule: event.recurrenceRule)
        attendees = event.attendees
        calendarId = event.calendarId
        availability = event.availability
        invited = Set(event.guests.filter { !$0.failed }.map { $0.email.lowercased() })
    }

    /// The form for editing the occurrences of `occurrence` that `scope` names:
    ///
    /// - `.all`, or a one-off event: the event from its own start (`init(editing:)`).
    /// - `.this`: the occurrence as it is shown, an exception's own fields included.
    /// - `.following`: the series as it would run from this occurrence, its COUNT less the
    ///   occurrences before.
    ///
    /// From the series' first occurrence `.following` is `.all`; `effectiveScope` says so.
    init(editing occurrence: EventOccurrence, scope: RecurrenceScope?, calendar: Calendar = .current) {
        guard let series = occurrence.series, let scope = Self.effectiveScope(occurrence, scope) else {
            self.init(editing: occurrence.event, calendar: calendar)
            return
        }
        switch scope {
        case .all:
            self.init(editing: series, calendar: calendar)
        case .this:
            self.init(editing: CalendarEvent(occurrence.event, start: occurrence.start, end: occurrence.end,
                                             recurrenceRule: occurrence.event.recurrenceRule), calendar: calendar)
        case .following:
            let at = occurrence.originalStart ?? occurrence.start
            let rule = RecurrenceExpander.rule(of: series, from: at, calendar: calendar)
            self.init(editing: CalendarEvent(series, start: at, end: at.addingTimeInterval(series.end.timeIntervalSince(series.start)),
                                             recurrenceRule: rule), calendar: calendar)
        }
    }

    /// The scope an edit of `occurrence` really has: "this and following" from a series' first
    /// occurrence is the whole series. Nil for a one-off event.
    static func effectiveScope(_ occurrence: EventOccurrence, _ scope: RecurrenceScope?) -> RecurrenceScope? {
        guard let series = occurrence.series, let scope else { return nil }
        if scope == .following, (occurrence.originalStart ?? occurrence.start) <= series.start { return .all }
        return scope
    }

    /// Changes the zone and keeps the clock times, as the iPhone's Calendar does: picking New
    /// York for a 10:00 event means 10:00 in New York, not the same instant shown as 13:00.
    mutating func setTimeZone(_ zone: TimeZone) {
        guard zone.identifier != timeZone.identifier else { return }
        var from = Calendar(identifier: .gregorian)
        from.timeZone = timeZone
        var to = from
        to.timeZone = zone
        let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        start = to.date(from: from.dateComponents(fields, from: start)) ?? start
        end = to.date(from: from.dateComponents(fields, from: end)) ?? end
        reencodingRepeatEnd { $0.timeZone = zone }
    }

    /// Switches between all-day and timed, keeping a repeat's end on the same day.
    mutating func setAllDay(_ allDay: Bool) {
        reencodingRepeatEnd { $0.allDay = allDay }
    }

    // MARK: - Repeat

    /// How the rule's end date is written for this event; see RepeatRule.
    var repeatContext: RepeatRule.Context { .init(allDay: allDay, timeZone: timeZone) }

    /// The rule as the form edits it: nil when the event doesn't repeat, or when its rule is one
    /// the form can't represent (`repeatOption` is then `.custom`, and saved as it was).
    var repeatRule: RepeatRule? {
        get { repeatOption.rule.flatMap { RepeatRule(parsing: $0, context: repeatContext) } }
        set { repeatOption = RepeatOption(rule: newValue?.rule(context: repeatContext)) }
    }

    /// An end date is written as an instant that depends on all-day and the zone, so a change to
    /// either writes it again for the same day. A rule without one is left exactly as it was.
    private mutating func reencodingRepeatEnd(_ change: (inout EventDraft) -> Void) {
        guard let rule = repeatRule, case .on = rule.end else { return change(&self) }
        change(&self)
        repeatRule = rule
    }

    // MARK: - Validation

    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why the form can't be saved, or `nil` when it can.
    var problem: String? {
        if trimmedTitle.isEmpty { return "An event needs a title." }
        if allDay ? day(end) < day(start) : end < start { return "The event ends before it starts." }
        if case .on(let last)? = repeatRule?.end, last.string < day(start) {
            return "The event stops repeating before it starts."
        }
        return nil
    }

    /// Adds a guest by email, ignoring case for duplicates. Returns whether it was added.
    @discardableResult
    mutating func addAttendee(_ raw: String) -> Bool {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.looksLikeEmail(email),
              !attendees.contains(where: { $0.caseInsensitiveCompare(email) == .orderedSame }) else { return false }
        attendees.append(email)
        return true
    }

    /// Adds a guest typed into the form.
    @discardableResult
    mutating func addTypedGuest(_ raw: String) -> Bool {
        guard addAttendee(raw), let added = attendees.last else { return false }
        typed.insert(added.lowercased())
        return true
    }

    /// Guests that saving would invite, if `inviteGuests`.
    var uninvited: [String] { attendees.filter { !invited.contains($0.lowercased()) } }

    /// On by itself only when every guest not invited yet was typed here: the rest may have come
    /// from a shared file, and inviting those would mail people the user never chose to.
    var inviteGuests: Bool {
        get { !uninvited.isEmpty && (inviteChoice ?? uninvited.allSatisfy { typed.contains($0.lowercased()) }) }
        set { inviteChoice = newValue }
    }

    /// The server takes any string; this only stops a typo like "ada" becoming a guest.
    static func looksLikeEmail(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !s.contains(" ")
    }

    // MARK: - Wire form

    /// The times as the web writes them: an all-day event is dates, `T00:00:00Z` to
    /// `T23:59:59Z` on its last day; a timed one is two instants.
    var wireTimes: (start: String, end: String) {
        if allDay { return ("\(day(start))T00:00:00Z", "\(day(end))T23:59:59Z") }
        return (ServerDate.format(start), ServerDate.format(end))
    }

    /// A timed event carries the zone it was entered in; an all-day one none, as on the web.
    var wireTimeZone: String? { allDay ? nil : timeZone.identifier }

    func createRequest() -> CreateEventRequest {
        let times = wireTimes
        return CreateEventRequest(
            title: trimmedTitle,
            description: nonEmpty(notes),
            startTime: times.start,
            endTime: times.end,
            allDay: allDay,
            location: nonEmpty(location),
            recurrenceRule: repeatOption.rule,
            attendees: attendees,
            timezone: wireTimeZone,
            calendarId: calendarId,
            // Busy is the server's default, so it isn't sent.
            availability: availability == .busy ? nil : availability,
            inviteGuests: inviteGuests ? true : nil
        )
    }

    /// Only what changed since `original`. The three time fields travel together, since each
    /// means something only beside the others.
    func updateRequest(from original: EventDraft) -> UpdateEventRequest {
        var request = UpdateEventRequest()
        if trimmedTitle != original.trimmedTitle { request.title = trimmedTitle }
        if trimmed(notes) != trimmed(original.notes) { request.description = trimmed(notes) }
        if trimmed(location) != trimmed(original.location) { request.location = trimmed(location) }
        if wireTimes != original.wireTimes || allDay != original.allDay {
            let times = wireTimes
            request.startTime = times.start
            request.endTime = times.end
            request.allDay = allDay
        }
        if wireTimeZone != original.wireTimeZone { request.timezone = wireTimeZone ?? "" }
        if repeatOption != original.repeatOption { request.recurrenceRule = repeatOption.rule ?? "" }
        if attendees != original.attendees { request.attendees = attendees }
        if let calendarId, calendarId != original.calendarId { request.calendarId = calendarId }
        if availability != original.availability { request.availability = availability }
        if inviteGuests { request.inviteGuests = true }
        return request
    }

    // MARK: - Helpers

    /// `yyyy-MM-dd` of `date` in the draft's zone.
    private func day(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let d = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", d.year!, d.month!, d.day!)
    }

    private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func nonEmpty(_ s: String) -> String? { trimmed(s).isEmpty ? nil : trimmed(s) }
}

// MARK: - Local edits

extension CalendarEvent {
    /// `event` as `draft` would leave it: what an edit made offline shows until the server has
    /// it. Times are read back from the wire form, so an all-day event is its dates, as a loaded
    /// one is.
    init(_ event: CalendarEvent, editedTo draft: EventDraft) {
        let times = draft.wireTimes
        self.init(id: event.id,
                  title: draft.trimmedTitle,
                  description: draft.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft.notes,
                  start: ServerDate.parse(times.start) ?? draft.start,
                  end: ServerDate.parse(times.end) ?? draft.end,
                  allDay: draft.allDay,
                  location: draft.location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft.location,
                  recurrenceRule: draft.repeatOption.rule,
                  attendees: draft.attendees,
                  source: event.source,
                  timezone: draft.wireTimeZone,
                  calendarId: draft.calendarId ?? event.calendarId,
                  availability: draft.availability,
                  guests: event.guests,
                  invitation: event.invitation)
    }
}
