import XCTest
@testable import NeutrinoCalendar

@MainActor
final class InvitationsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    private func date(_ iso: String) -> Date { ServerDate.parse(iso)! }

    private func event(attendees: [String] = [], guests: [EventGuest] = [], invitation: EventInvitedBy? = nil) -> CalendarEvent {
        CalendarEvent(id: "e", title: "Lunch", start: date("2026-10-01T09:00:00Z"), end: date("2026-10-01T10:00:00Z"),
                      attendees: attendees, guests: guests, invitation: invitation)
    }

    private func service(status: Int = 200, body: String) -> InvitationsService {
        MockURLProtocol.respond(status: status, body: body)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return InvitationsService(client: CalendarAPIClient(session: URLSession(configuration: config),
                                                            baseURL: { "https://example.test" }, token: { "tok" }))
    }

    private static let list = """
    {"invitations":[
      {"id":"i1","organizerName":"Ada","organizerEmail":"ada@x.org","email":"bob@x.org","reply":"pending","eventId":null,
       "event":{"title":"Lunch","description":null,"location":"Room 1","startTime":"2099-01-05T10:00:00Z",
                "endTime":"2099-01-05T11:00:00Z","allDay":false,"timezone":null,"recurrenceRule":"FREQ=WEEKLY"}},
      {"id":"i2","organizerName":"Cy","organizerEmail":"cy@x.org","email":"bob@x.org","reply":"declined","eventId":null,
       "event":{"title":"Gym","description":null,"location":null,"startTime":"2099-01-06T00:00:00Z",
                "endTime":"2099-01-06T23:59:59Z","allDay":true,"timezone":null,"recurrenceRule":null}}]}
    """

    // MARK: - Who is invited

    func testGuestsTypedInAreInvitedUnlessTurnedOff() {
        var draft = EventDraft(newOn: date("2026-10-01T09:00:00Z"))
        draft.title = "Lunch"
        XCTAssertNil(draft.createRequest().inviteGuests)
        XCTAssertTrue(draft.addTypedGuest("Bob@x.org"))
        XCTAssertFalse(draft.addTypedGuest("bob@X.org"), "already a guest")
        XCTAssertEqual(draft.createRequest().inviteGuests, true)
        draft.inviteGuests = false
        XCTAssertNil(draft.createRequest().inviteGuests)
    }

    func testGuestsFromAFileOrAlreadyOnTheEventAreNotInvitedUnlessAsked() {
        var draft = EventDraft(editing: event(attendees: ["boss@y.org"]))
        let original = draft
        XCTAssertFalse(draft.inviteGuests)
        draft.addTypedGuest("bob@x.org")
        XCTAssertNil(draft.updateRequest(from: original).inviteGuests, "the boss would be invited too")
        draft.inviteGuests = true
        XCTAssertEqual(draft.updateRequest(from: original).inviteGuests, true)
    }

    func testThoseAlreadyInvitedAreNotInvitedAgainButFailedOnesCanBe() {
        let guests = [EventGuest(email: "bob@x.org", reply: .accepted, failed: false),
                      EventGuest(email: "cy@x.org", reply: .pending, failed: true)]
        let draft = EventDraft(editing: event(attendees: ["Bob@x.org", "cy@x.org"], guests: guests))
        XCTAssertEqual(draft.uninvited, ["cy@x.org"])
    }

    // MARK: - A guest's copy

    func testSomebodyElsesEventCannotBeEdited() {
        let mine = EventInvitedBy(invitationId: "i1", organizerName: "Ada", organizerEmail: "ada@x.org", reply: .accepted)
        XCTAssertTrue(CalendarRules([]).isEditable(event()))
        XCTAssertFalse(CalendarRules([]).isEditable(event(invitation: mine)))
        let moved = CalendarEvent(event(invitation: mine), start: date("2026-10-02T09:00:00Z"),
                                  end: date("2026-10-02T10:00:00Z"), recurrenceRule: nil)
        XCTAssertEqual(moved.invitation, mine, "each occurrence of a series keeps it")
    }

    func testDecodesRepliesAndTheInvitation() throws {
        let json = """
        {"id":"e","title":"Lunch","startTime":"2026-10-01T09:00:00Z","endTime":"2026-10-01T10:00:00Z",
         "guests":[{"email":"bob@x.org","reply":"tentative","failed":false}],
         "invitation":{"invitationId":"i1","organizerName":"Ada","organizerEmail":"ada@x.org","reply":"accepted"}}
        """
        let event = try JSONDecoder().decode(CalendarEvent.self, from: Data(json.utf8))
        XCTAssertEqual(event.guests.map(\.summary), ["Maybe"])
        XCTAssertEqual(event.invitation?.reply, .accepted)
    }

    // MARK: - The list

    func testListsAndNamesWhatIsWaiting() async {
        let service = service(body: Self.list)
        XCTAssertFalse(service.isSupported)
        await service.reload()
        XCTAssertTrue(service.isSupported)
        XCTAssertEqual(service.waiting.map(\.id), ["i1"])
        XCTAssertEqual(InvitationsBanner.title(service.waiting), "Ada invited you to Lunch")
        XCTAssertTrue(service.invitations[0].when.contains("2099") || service.invitations[0].when.contains("Jan"))
    }

    func testAnswers() async throws {
        let service = service(body: Self.list)
        let taken = await service.answer("i1", .tentative)
        XCTAssertTrue(taken)
        let request = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(request.url?.path, "/api/v1/calendar/invitations/i1/reply")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(service.invitations.count, 2, "the list is read again")
    }

    func testACancelledEventIsExplained() async {
        let service = service(status: 410, body: "{}")
        let taken = await service.answer("i1", .accepted)
        XCTAssertFalse(taken)
        XCTAssertEqual(service.error, "This event was cancelled, or you are no longer invited.")
    }

    func testAnOlderServerOffersNoInviting() async {
        let service = service(status: 404, body: "{}")
        await service.reload()
        XCTAssertFalse(service.isSupported)
    }
}
