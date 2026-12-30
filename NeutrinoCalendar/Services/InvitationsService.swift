import Foundation
import os.log

/// Invitations to events still to come, and answering them. Loaded with everything else by
/// `CalendarSync`.
@MainActor
final class InvitationsService: ObservableObject {
    @Published private(set) var invitations: [Invitation] = []
    /// Whether the server can invite guests. Until it has said so, the event form must not offer
    /// to: an older server would take the request and tell nobody.
    @Published private(set) var isSupported = false
    /// The invitation being answered.
    @Published private(set) var answering: String?
    @Published var error: String?

    private let client: CalendarAPIClient
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoCalendar",
                                category: "InvitationsService")

    init(client: CalendarAPIClient) {
        self.client = client
    }

    var waiting: [Invitation] { invitations.filter { $0.reply == .pending } }

    func reload() async {
        do {
            invitations = try await client.invitations()
            isSupported = true
        } catch let error as CalendarAPIError where error.isNotFound {
            invitations = []
            isSupported = false
        } catch {
            logger.error("reload failed: \(error, privacy: .public)")
        }
    }

    /// Sends the answer. Returns whether it was taken; `error` says why not. The caller refreshes
    /// the events: yes or maybe puts the event in the calendar, and no takes it out.
    @discardableResult
    func answer(_ id: String, _ reply: InvitationReply) async -> Bool {
        answering = id
        error = nil
        defer { answering = nil }
        do {
            try await client.answerInvitation(id: id, reply)
            await reload()
            return true
        } catch let error as CalendarAPIError where error.isNotFound || error == .serverError(statusCode: 410) {
            self.error = "This event was cancelled, or you are no longer invited."
            await reload()
        } catch {
            self.error = error.localizedDescription
        }
        return false
    }

    func reset() {
        invitations = []
        isSupported = false
        error = nil
    }
}
