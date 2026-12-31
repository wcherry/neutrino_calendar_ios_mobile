import Foundation

/// Invitations to events, as `neutrino/agent_docs/calendar-invitations.md` describes them.
enum InvitationReply: String, Codable, Hashable {
    case pending, accepted, declined, tentative

    /// What a guest can answer, in the order the buttons are shown.
    static let answers: [InvitationReply] = [.accepted, .tentative, .declined]

    var label: String {
        switch self {
        case .pending:   return "No reply yet"
        case .accepted:  return "Yes"
        case .tentative: return "Maybe"
        case .declined:  return "No"
        }
    }
}

/// A guest who was invited, and what they said. Only the organiser is told.
struct EventGuest: Decodable, Hashable {
    let email: String
    let reply: InvitationReply
    /// The invitation could not be delivered.
    let failed: Bool

    var summary: String { failed ? "Could not be reached" : reply.label }
}

/// On a guest's copy of somebody else's event: who invited them, and their own answer.
struct EventInvitedBy: Decodable, Hashable {
    let invitationId: String
    let organizerName: String
    let organizerEmail: String
    var reply: InvitationReply
}

/// One row of `GET /api/v1/calendar/invitations`.
struct Invitation: Decodable, Identifiable, Equatable {
    let id: String
    let organizerName: String
    let organizerEmail: String
    let reply: InvitationReply
    let event: Details

    struct Details: Decodable, Equatable {
        let title: String
        let location: String?
        let startTime: String
        let endTime: String
        let allDay: Bool
        let recurrenceRule: String?
    }

    /// "Mon, Jan 5 · 10:00 – 11:00 AM", as the event's own screen writes it.
    var when: String {
        guard let start = ServerDate.parse(event.startTime), let end = ServerDate.parse(event.endTime) else { return "" }
        let occurrence = EventOccurrence(event: CalendarEvent(id: id, title: event.title, start: start, end: end,
                                                              allDay: event.allDay), start: start, end: end)
        var parts = [EventFormatting.dateSummary(occurrence), EventFormatting.timeSummary(occurrence)]
        if let rule = event.recurrenceRule, !rule.isEmpty { parts.append(EventFormatting.recurrenceSummary(rule)) }
        return parts.joined(separator: " · ")
    }
}

struct ListInvitationsResponse: Decodable {
    let invitations: [Invitation]
}

struct InvitationReplyRequest: Encodable {
    let reply: InvitationReply
}
