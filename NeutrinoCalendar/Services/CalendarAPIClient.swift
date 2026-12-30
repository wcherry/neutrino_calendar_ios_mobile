import Foundation
import os.log
import NeutrinoCore
import NeutrinoAuth

// MARK: - CalendarAPIError

enum CalendarAPIError: LocalizedError, Equatable {
    case notAuthenticated
    case networkError(String)
    case serverError(statusCode: Int)
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:           return "You are not signed in."
        case .networkError:               return "A network error occurred. Please check your connection."
        case .serverError(let code):      return "Server error (\(code))."
        case .decodingError:              return "The server sent something this version of Calendar can't read."
        }
    }

    /// The request never got an answer: offline, or the server unreachable. The one failure a
    /// retry later can fix, and so the one a write is queued for.
    var isNetwork: Bool {
        if case .networkError = self { return true }
        return false
    }

    /// The server answered 404: the thing is gone, deleted here or somewhere else.
    var isNotFound: Bool { self == .serverError(statusCode: 404) }
}

// MARK: - CalendarAPIClient

/// Authorized requests to `/api/v1/calendar`.
///
/// Shaped like the Notes app's service helpers: refresh the token if it is about to expire, attach
/// it, send, and map anything outside 2xx onto one error type. The session and the token source
/// are injected so tests can run against `MockURLProtocol` without a Keychain.
@MainActor
final class CalendarAPIClient {

    private let session: URLSession
    private let baseURL: () -> String
    private let token: () async -> String?
    private let onUnauthorized: () -> Void

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoCalendar",
                                category: "CalendarAPIClient")

    /// Sent as `X-Neutrino-Client-Id` on every request, and compared with a live signal's
    /// `originClientId`, so the app can skip the echo of its own writes. New each launch: it names
    /// this running app, not the device.
    static let clientID = UUID().uuidString
    static let clientIDHeader = "X-Neutrino-Client-Id"

    init(session: URLSession = .shared,
         baseURL: @escaping () -> String = { NeutrinoStorage.serverHost },
         token: @escaping () async -> String?,
         onUnauthorized: @escaping () -> Void = {}) {
        self.session = session
        self.baseURL = baseURL
        self.token = token
        self.onUnauthorized = onUnauthorized
    }

    /// The client the app uses: the configured server, and `authService`'s token, refreshed first.
    ///
    /// A 401 signs the user out, as `AuthService.loadProfile` does. The token was refreshed just
    /// before the request, so a rejection means the session is over, not stale. It also covers a
    /// reinstall: iOS keeps an app's Keychain items when the app is deleted but not its
    /// UserDefaults, so a reinstalled app can wake up holding a token for one server while
    /// pointed at another. Without this it would look signed in and fail every request.
    convenience init(authService: AuthService) {
        self.init(token: { [weak authService] in
            guard let authService else { return nil }
            await authService.refreshTokenIfNeeded()
            return authService.accessToken()
        }, onUnauthorized: { [weak authService] in
            authService?.logout()
        })
    }

    // MARK: - Endpoints

    /// Events overlapping `[from, to]`, plus every recurring event that starts by `to` — the
    /// server returns recurring masters whatever their end, since their later occurrences may fall
    /// in the range — and every exception of those. Expansion is the caller's job.
    func events(from: Date, to: Date) async throws -> [CalendarEvent] {
        let response: ListEventsResponse = try await get("/api/v1/calendar/events", query: [
            URLQueryItem(name: "from", value: ServerDate.format(from)),
            URLQueryItem(name: "to", value: ServerDate.format(to)),
            URLQueryItem(name: "exceptions", value: "true"),
        ])
        return response.events
    }

    /// Invitations to events still to come, soonest first, answered ones included.
    func invitations() async throws -> [Invitation] {
        let response: ListInvitationsResponse = try await get("/api/v1/calendar/invitations")
        return response.invitations
    }

    func answerInvitation(id: String, _ reply: InvitationReply) async throws {
        _ = try await send("POST", "/api/v1/calendar/invitations/\(id)/reply", body: InvitationReplyRequest(reply: reply))
    }

    func attachments(forEvent eventID: String) async throws -> [EventAttachment] {
        let response: ListAttachmentsResponse = try await get("/api/v1/calendar/events/\(eventID)/attachments")
        return response.attachments
    }

    func addEventAttachment(eventID: String, _ request: CreateAttachmentRequest) async throws -> Attachment {
        try decode(try await send("POST", "/api/v1/calendar/events/\(eventID)/attachments", body: request),
                   path: "events/{id}/attachments")
    }

    func deleteEventAttachment(eventID: String, attachmentID: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/events/\(eventID)/attachments/\(attachmentID)")
    }

    /// Every reminder the user has, linked or not. The server can filter by `eventId` or `taskId`,
    /// but one list is what the Reminders tab and the event screens both draw from.
    func reminders() async throws -> [Reminder] {
        let response: ListRemindersResponse = try await get("/api/v1/calendar/reminders")
        return response.reminders
    }

    func createReminder(_ request: CreateReminderRequest) async throws -> Reminder {
        try decode(try await send("POST", "/api/v1/calendar/reminders", body: request), path: "reminders")
    }

    /// The server's answer, not the request, is the new state: completing a recurring reminder
    /// comes back open, at its next due time.
    func updateReminder(id: String, _ request: UpdateReminderRequest) async throws -> Reminder {
        try decode(try await send("PATCH", "/api/v1/calendar/reminders/\(id)", body: request), path: "reminders/{id}")
    }

    func deleteReminder(id: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/reminders/\(id)")
    }

    /// "Delete this reminder" for a repeating one: moves it on to its next occurrence, stepped in
    /// `timezone`, or deletes it once its rule has run out.
    func skipReminder(id: String, timezone: String) async throws -> SkipReminderResponse {
        try decode(try await send("POST", "/api/v1/calendar/reminders/\(id)/skip",
                                  body: SkipReminderRequest(timezone: timezone)),
                   path: "reminders/{id}/skip")
    }

    /// "Edit this reminder" for a repeating one: the current occurrence becomes a one-off with the
    /// changes, and the series moves on.
    func editReminderOccurrence(id: String, _ request: ReminderOccurrenceRequest) async throws -> ReminderOccurrenceResponse {
        try decode(try await send("POST", "/api/v1/calendar/reminders/\(id)/occurrence", body: request),
                   path: "reminders/{id}/occurrence")
    }

    /// What changed since `since` (a previous answer's `cursor`); with no cursor, only a cursor to
    /// start from. Take one before loading, so nothing changed during the load is missed.
    func eventChanges(since: String?) async throws -> EventChanges {
        try await get("/api/v1/calendar/events/changes",
                      query: (since.map { [URLQueryItem(name: "since", value: $0)] } ?? [])
                          + [URLQueryItem(name: "exceptions", value: "true")])
    }

    /// Asks the server to pull from every connected provider (Google, Outlook, Apple) now. Answers
    /// once the pull is done, so a reload straight after sees what it brought in.
    func triggerProviderSync() async throws {
        _ = try await send("POST", "/api/v1/calendar/sync/trigger", body: TriggerSyncRequest())
    }

    func reminder(id: String) async throws -> Reminder {
        try await get("/api/v1/calendar/reminders/\(id)")
    }

    /// Sends a write that was queued while offline, exactly as it was first attempted.
    func replay(_ write: PendingWrite) async throws {
        _ = try await send(write.method, write.path, bodyData: write.body)
    }

    func event(id: String) async throws -> CalendarEvent {
        try await get("/api/v1/calendar/events/\(id)")
    }

    func createEvent(_ request: CreateEventRequest) async throws -> CalendarEvent {
        try decode(try await send("POST", "/api/v1/calendar/events", body: request), path: "events")
    }

    /// A partial update, despite the verb: absent fields are left alone.
    func updateEvent(id: String, _ request: UpdateEventRequest) async throws -> CalendarEvent {
        try decode(try await send("PUT", "/api/v1/calendar/events/\(id)", body: request), path: "events/{id}")
    }

    /// Deletes the event, and with it every occurrence of a repeating one and its guests.
    func deleteEvent(id: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/events/\(id)")
    }

    // MARK: - One occurrence of a repeating event
    //
    // An occurrence is named by its series and its start in it, before any edit: the key of its
    // exception on the server. See `neutrino/agent_docs/recurrence-exceptions.md`.

    static func occurrencePath(series: String, originalStart: Date) -> String {
        "/api/v1/calendar/events/\(series)/occurrences/\(ServerDate.format(originalStart))"
    }

    /// "This event": saves the changes to one occurrence only, and answers with its exception.
    func editOccurrence(series: String, originalStart: Date, _ request: UpdateEventRequest) async throws -> CalendarEvent {
        try decode(try await send("PUT", Self.occurrencePath(series: series, originalStart: originalStart), body: request),
                   path: "events/{id}/occurrences/{start}")
    }

    /// "Delete this event".
    func cancelOccurrence(series: String, originalStart: Date) async throws {
        _ = try await send("DELETE", Self.occurrencePath(series: series, originalStart: originalStart))
    }

    /// "This and following": ends the series before the occurrence and starts a new one there,
    /// with the changes. Answers with the new series.
    func splitEvent(series: String, _ request: SplitEventRequest) async throws -> CalendarEvent {
        try decode(try await send("POST", "/api/v1/calendar/events/\(series)/split", body: request),
                   path: "events/{id}/split")
    }

    /// "Delete this and following events": ends the series before the occurrence.
    func deleteEvent(id: String, fromOccurrence start: Date) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/events/\(id)",
                           query: [URLQueryItem(name: "fromOccurrence", value: ServerDate.format(start))])
    }

    // MARK: - Calendars

    /// Every calendar, the default first, hidden ones included: hiding is the client's to apply.
    func calendars() async throws -> [UserCalendar] {
        let response: ListCalendarsResponse = try await get("/api/v1/calendar/calendars")
        return response.calendars
    }

    /// 409 for a country already added.
    func createCalendar(_ request: CreateCalendarRequest) async throws -> UserCalendar {
        try decode(try await send("POST", "/api/v1/calendar/calendars", body: request), path: "calendars")
    }

    func updateCalendar(id: String, _ request: UpdateCalendarRequest) async throws -> UserCalendar {
        try decode(try await send("PATCH", "/api/v1/calendar/calendars/\(id)", body: request), path: "calendars/{id}")
    }

    /// Deletes the calendar and its events. 400 for the default calendar, 409 for a provider's
    /// while its account is connected.
    func deleteCalendar(id: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/calendars/\(id)")
    }

    // MARK: - Tasks

    /// Every task, in `position` order. A bare array, unlike the other list endpoints.
    func tasks() async throws -> [CalendarTask] {
        try await get("/api/v1/calendar/tasks")
    }

    func createTask(_ request: CreateTaskRequest) async throws -> CalendarTask {
        try decode(try await send("POST", "/api/v1/calendar/tasks", body: request), path: "tasks")
    }

    func updateTask(id: String, _ request: UpdateTaskRequest) async throws -> CalendarTask {
        try await updateTaskReportingNext(id: id, request).task
    }

    /// `updateTask`, keeping the `nextTask` the server creates when this completes a repeating task.
    func updateTaskReportingNext(id: String, _ request: UpdateTaskRequest) async throws -> UpdatedTask {
        try decode(try await send("PATCH", "/api/v1/calendar/tasks/\(id)", body: request), path: "tasks/{id}")
    }

    /// Sets the order of the tasks named, first to last. The web sends only the open tasks, and so
    /// does this: done tasks keep whatever positions they had.
    func reorderTasks(ids: [String]) async throws {
        _ = try await send("POST", "/api/v1/calendar/tasks/reorder", body: ReorderTasksRequest(taskIds: ids))
    }

    /// Puts the task on the calendar, or moves the event it is already on; answers with the event.
    @discardableResult
    func scheduleTask(id: String, _ request: ScheduleTaskRequest) async throws -> CalendarEvent {
        try decode(try await send("POST", "/api/v1/calendar/tasks/\(id)/event", body: request),
                   path: "tasks/{id}/event")
    }

    /// Takes the task off the calendar, deleting its event; answers with the task.
    func unscheduleTask(id: String) async throws -> CalendarTask {
        try decode(try await send("DELETE", "/api/v1/calendar/tasks/\(id)/event"), path: "tasks/{id}/event")
    }

    // MARK: - Saved places

    /// The user's saved places, as ciphertext; `PlacesService` decrypts them.
    func taskPlaces() async throws -> [TaskPlaceRecord] {
        let response: TaskPlacesResponse = try await get("/api/v1/calendar/task-places")
        return response.places
    }

    func createTaskPlace(_ request: SaveTaskPlaceRequest) async throws -> TaskPlaceRecord {
        try decode(try await send("POST", "/api/v1/calendar/task-places", body: request), path: "task-places")
    }

    func updateTaskPlace(id: String, _ request: SaveTaskPlaceRequest) async throws -> TaskPlaceRecord {
        try decode(try await send("PATCH", "/api/v1/calendar/task-places/\(id)", body: request),
                   path: "task-places/{id}")
    }

    /// The server clears `geo_place_id` on every task that used it.
    func deleteTaskPlace(id: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/task-places/\(id)")
    }

    func taskAttachments(taskID: String) async throws -> [TaskAttachment] {
        let response: ListTaskAttachmentsResponse = try await get("/api/v1/calendar/tasks/\(taskID)/attachments")
        return response.attachments
    }

    func addTaskNote(taskID: String, note: String) async throws -> TaskAttachment {
        try await addTaskAttachment(taskID: taskID, .note(note))
    }

    func addTaskAttachment(taskID: String, _ request: CreateAttachmentRequest) async throws -> Attachment {
        try decode(try await send("POST", "/api/v1/calendar/tasks/\(taskID)/attachments", body: request),
                   path: "tasks/{id}/attachments")
    }

    func deleteTaskAttachment(taskID: String, attachmentID: String) async throws {
        _ = try await send("DELETE", "/api/v1/calendar/tasks/\(taskID)/attachments/\(attachmentID)")
    }

    // MARK: - Drive

    /// A folder's subfolders and files. The root's id is the user's id.
    func driveFolder(id: String) async throws -> DriveFolderContents {
        try await get("/api/v1/drive/folders/\(id)")
    }

    func createDriveFolder(name: String, parentID: String? = nil) async throws -> DriveFolder {
        try decode(try await send("POST", "/api/v1/drive/folders",
                                  body: CreateFolderRequest(name: name, parentId: parentID)),
                   path: "drive/folders")
    }

    func driveFileMetadata(id: String) async throws -> DriveFile {
        try await get("/api/v1/drive/files/\(id)/metadata")
    }

    /// The file's stored bytes: ciphertext for an encrypted file.
    func driveFileContent(id: String) async throws -> Data {
        try await send("GET", "/api/v1/drive/files/\(id)")
    }

    /// The file's sealed DEK, or nil when none is stored for this user (a plaintext file).
    func driveFileKey(id: String) async throws -> DriveFileKey? {
        do {
            return try await get("/api/v1/drive/files/\(id)/key")
        } catch let error as CalendarAPIError where error.isNotFound {
            return nil
        }
    }

    func setDriveFileKey(id: String, _ key: DriveFileKey) async throws {
        _ = try await send("PUT", "/api/v1/drive/files/\(id)/key", body: key)
    }

    /// Posts an already-encrypted file. Part order matters: the server stops reading at the file
    /// part, so every field goes before it.
    func uploadDriveFile(ciphertext: Data, name: String, mimeType: String, folderID: String?,
                         encryptedMetadata: String) async throws -> DriveFile {
        var form = MultipartFormBody()
        form.appendField(name: "encrypted_metadata", value: encryptedMetadata)
        form.appendField(name: "folder_id", value: folderID)
        form.appendFile(name: "file", fileName: name, mimeType: mimeType, data: ciphertext)
        return try decode(try await send("POST", "/api/v1/drive/files/upload",
                                         bodyData: form.finalized(), contentType: form.contentType),
                          path: "drive/files/upload")
    }

    /// Moves a file to the Drive trash.
    func trashDriveFile(id: String) async throws {
        _ = try await send("DELETE", "/api/v1/drive/files/\(id)")
    }

    // MARK: - Transport

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try decode(try await send("GET", path, query: query), path: path)
    }

    private func decode<T: Decodable>(_ data: Data, path: String) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            logger.error("decode error \(path, privacy: .public): \(error, privacy: .public)")
            throw CalendarAPIError.decodingError(String(describing: error))
        }
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      body: (any Encodable)? = nil) async throws -> Data {
        try await send(method, path, query: query, bodyData: body.map { try JSONEncoder().encode($0) })
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      bodyData: Data?, contentType: String = "application/json") async throws -> Data {
        guard var components = URLComponents(string: baseURL() + path) else {
            throw CalendarAPIError.serverError(statusCode: 0)
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw CalendarAPIError.serverError(statusCode: 0) }

        guard let token = await token() else {
            logger.error("no access token; the user must sign in again")
            throw CalendarAPIError.notAuthenticated
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.clientID, forHTTPHeaderField: Self.clientIDHeader)
        if let bodyData {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }

        logger.debug("--> \(method, privacy: .public) \(path, privacy: .public)")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, retry: .default)
        } catch {
            logger.error("network error \(path, privacy: .public): \(error, privacy: .public)")
            throw CalendarAPIError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw CalendarAPIError.serverError(statusCode: 0)
        }
        logger.debug("<-- \(http.statusCode) \(path, privacy: .public) (\(data.count) bytes)")
        if http.statusCode == 401 {
            logger.error("401 from \(path, privacy: .public); ending the session")
            onUnauthorized()
            throw CalendarAPIError.notAuthenticated
        }
        guard (200...299).contains(http.statusCode) else {
            throw CalendarAPIError.serverError(statusCode: http.statusCode)
        }
        return data
    }
}

// MARK: - Sync DTOs

/// `EventChangesResponse` in `neutrino/src/calendar/events/dto.rs`.
struct EventChanges: Decodable {
    let events: [CalendarEvent]
    let deletedIds: [String]
    /// Pass as `since` next time.
    let cursor: String
    /// The cursor is older than the server keeps deletions for: drop everything and load afresh.
    let fullResyncRequired: Bool
}

/// No connection id: sync every provider the user has connected.
struct TriggerSyncRequest: Encodable {}
