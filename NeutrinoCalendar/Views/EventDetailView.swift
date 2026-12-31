import SwiftUI

/// One occurrence of an event. Neutrino's own events can be edited and deleted from here, unless
/// their calendar is read-only. Events synced from Google, Outlook or iCloud are read-only unless
/// their calendar syncs both ways, and a holiday always is: it is computed here, with no event on the server behind it, so it has no reminders or attachments either.
struct EventDetailView: View {
    @EnvironmentObject var events: EventsService
    @EnvironmentObject var reminders: RemindersService
    @EnvironmentObject var invitations: InvitationsService
    @Environment(\.dismiss) private var dismiss

    /// Held as state so an edit can show its result here without a round trip.
    @State private var occurrence: EventOccurrence
    @State private var editing: EventEditorView.Mode?

    init(occurrence: EventOccurrence) {
        _occurrence = State(initialValue: occurrence)
    }

    @State private var customReminder: ReminderEditorView.Mode?
    /// A repeating event's Edit, waiting on which occurrences it is for.
    @State private var choosingEditScope = false
    /// A repeating reminder's delete, waiting on which occurrences it is for.
    @State private var deletingReminder: Reminder?
    @StateObject private var attachmentsPresenter = AttachmentsPresenter()


    private var event: CalendarEvent { occurrence.event }
    private var calendar: UserCalendar? { events.rules.calendar(of: event) }
    private var isEditable: Bool { events.rules.isEditable(event) }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(event.title)
                            .font(.title2.weight(.semibold))
                        Spacer(minLength: 0)
                        if let badge = event.source.badge {
                            SourceBadge(text: badge)
                        }
                    }
                    if let calendar {
                        HStack(spacing: 6) {
                            Circle().fill(Color(hex: calendar.color) ?? .accentColor).frame(width: 10, height: 10)
                            Text(calendar.name)
                            if events.rules.isReadOnly(event) {
                                Label("Read-only", systemImage: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                    Text(EventFormatting.dateSummary(occurrence))
                    Text(EventFormatting.timeSummary(occurrence))
                        .foregroundStyle(.secondary)
                    if !event.source.isComputed {
                        HStack(spacing: 6) {
                            AvailabilityFill(availability: event.availability,
                                             color: Color(hex: calendar?.color ?? "") ?? .accentColor,
                                             cornerRadius: 3, tint: 0.35)
                                .frame(width: 18, height: 11)
                                .accessibilityHidden(true)
                            Text("Show as \(event.availability.label)")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    if let original = EventFormatting.originalTimeZoneSummary(occurrence) {
                        Text(original)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let rule = (occurrence.series ?? event).recurrenceRule, !rule.isEmpty {
                        Label(EventFormatting.recurrenceSummary(rule), systemImage: "repeat")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                if event.readOnly {
                    Text("Only whoever organises this event, or wherever it was made, can change it.")
                } else if let badge = event.source.badge, events.rules.reachesItsSource(event) {
                    Text("Synced with \(badge). Changes you make here are made there too.")
                } else if let badge = event.source.badge {
                    Text("Synced from \(badge). Edit it there, or turn on sending changes back in Settings on the web.")
                } else if event.source == .holidays {
                    Text("A public holiday, worked out on this iPhone from the holiday calendar you added.")
                } else if let invitation = event.invitation {
                    Text("\(invitation.organizerName) (\(invitation.organizerEmail)) invited you. Only they can change it.")
                } else if events.rules.isReadOnly(event) {
                    Text("This calendar is read-only, so its events can't be changed.")
                }
            }

            if let invitation = event.invitation {
                Section("Are You Going?") {
                    AnswerButtons(reply: invitation.reply, isBusy: invitations.answering != nil) { reply in
                        Task { await answer(invitation, reply) }
                    }
                    if let error = invitations.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
            }

            if let location = event.location, !location.isEmpty {
                Section("Location") {
                    Label(location, systemImage: "mappin.and.ellipse")
                        .textSelection(.enabled)
                }
            }

            if let description = event.description, !description.isEmpty {
                Section("Notes") {
                    Text(description)
                        .textSelection(.enabled)
                }
            }

            if !event.attendees.isEmpty {
                Section("Guests (\(event.attendees.count))") {
                    ForEach(event.attendees, id: \.self) { email in
                        let guest = event.guests.first { $0.email.caseInsensitiveCompare(email) == .orderedSame }
                        HStack {
                            Label(email, systemImage: "person.circle")
                                .textSelection(.enabled)
                            if let guest {
                                Spacer(minLength: 8)
                                Text(guest.summary)
                                    .font(.footnote)
                                    .foregroundStyle(guest.failed ? Color.orange : .secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            // Nothing on the server to remind about or attach to.
            if !event.source.isComputed {
                remindersSection

                AttachmentsSection(owner: events.attachmentOwner(event), presenter: attachmentsPresenter)
            }
        }
        .densityList()
        .attachmentPresentations(attachmentsPresenter)
        .navigationTitle("Event")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !reminders.hasLoaded && !event.source.isComputed { await reminders.reload() } }
        .sheet(item: $customReminder) { ReminderEditorView(mode: $0) }
        .sheet(item: $editing) { mode in
            EventEditorView(mode: mode) { saved in applyEdit(saved) }
        }
        .recurrenceScopeDialog("Edit Repeating Event", kind: .event, isPresented: $choosingEditScope) { scope in
            editing = .edit(occurrence, scope)
        }
        .recurrenceScopeDialog("Delete Repeating Reminder", kind: .reminder, destructive: true,
                               item: $deletingReminder) { reminder, scope in
            Task { await reminders.delete(reminder, scope: scope) }
        }
        .toolbar {
            if isEditable {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") {
                        if occurrence.isRepeating { choosingEditScope = true } else { editing = .edit(occurrence, nil) }
                    }
                }
            }
        }
    }

    /// Shows an edit's result. A one-off event is followed to its new time; a repeating one
    /// can't be, since which occurrence this was is gone once the series moves, so the screen
    /// closes and the calendar shows the new series. A deleted event closes it too.
    private func applyEdit(_ saved: CalendarEvent?) {
        guard let saved, !saved.isRecurring, saved.recurringEventId == nil, !occurrence.isRepeating else {
            dismiss()
            return
        }
        occurrence = EventOccurrence(event: saved, start: saved.start, end: saved.end)
    }

    /// Sends the user's answer. A no takes the event out of their calendar, so its screen closes.
    private func answer(_ invitation: EventInvitedBy, _ reply: InvitationReply) async {
        guard await invitations.answer(invitation.invitationId, reply) else { return }
        await events.pullChanges()
        if reply == .declined { return dismiss() }
        var event = occurrence.event
        event.invitation?.reply = reply
        occurrence = EventOccurrence(event: event, start: occurrence.start, end: occurrence.end,
                                     series: occurrence.series, originalStart: occurrence.originalStart)
    }

    // MARK: - Reminders

    private var eventReminders: [Reminder] { reminders.reminders(forEvent: event.id) }

    /// The event's reminders, and the web's presets for adding one. A preset is timed from this
    /// occurrence's start, which is what the web does too: its detail panel is handed the expanded
    /// occurrence. Presets already used, or already in the past, are left out.
    private var remindersSection: some View {
        Section("Reminders") {
            ForEach(eventReminders) { reminder in
                ReminderRow(reminder: reminder, showsLink: false)
                    .densityRow()
                    .swipeActions {
                        Button(role: .destructive) {
                            if reminder.recurrenceRule != nil { deletingReminder = reminder } else { Task { await reminders.delete(reminder) } }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
            Menu {
                ForEach(availablePresets) { preset in
                    Button(preset.label) { Task { await add(preset) } }
                }
                Divider()
                Button("Custom…") { customReminder = .create(link: .event(event.id), due: occurrence.start) }
            } label: {
                // Full width: a menu in a list row answers only on its label, so without this a
                // tap on the empty right-hand side of the row does nothing.
                Label("Add Reminder", systemImage: "bell.badge")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
    }

    private var availablePresets: [ReminderPreset] {
        let taken = Set(eventReminders.map(\.due))
        let now = Date()
        return ReminderPreset.all.filter { preset in
            let due = dueTime(for: preset)
            return due > now && !taken.contains(due)
        }
    }

    private func dueTime(for preset: ReminderPreset) -> Date {
        occurrence.start.addingTimeInterval(-TimeInterval(preset.minutes * 60))
    }

    private func add(_ preset: ReminderPreset) async {
        do {
            // Titled after the event, as the web titles the reminders it makes for one.
            try await reminders.create(title: event.title, due: dueTime(for: preset), rule: nil, eventID: event.id)
        } catch {
            reminders.error = error.localizedDescription
        }
    }
}
