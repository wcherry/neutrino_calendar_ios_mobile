import SwiftUI
import NeutrinoUI

/// Yes, Maybe and No, with the answer already given marked.
struct AnswerButtons: View {
    let reply: InvitationReply
    var isBusy = false
    let onAnswer: (InvitationReply) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(InvitationReply.answers, id: \.self) { answer in
                let chosen = answer == reply
                Button { if !chosen { onAnswer(answer) } } label: {
                    Text(answer.label)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(chosen ? Color.accentColor : Color.secondary.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(chosen ? Color.white : Color.primary)
                }
                // Borderless: in a list row, a plain button would make the whole row one button.
                .buttonStyle(.borderless)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .disabled(isBusy)
    }
}

/// Every invitation to something still to come, answered ones too, so an answer can be changed.
struct InvitationsView: View {
    @EnvironmentObject var invitations: InvitationsService
    @EnvironmentObject var events: EventsService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let error = invitations.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if invitations.invitations.isEmpty {
                    Text("You have no invitations to anything still to come.").foregroundStyle(.secondary)
                }
                ForEach(invitations.invitations) { invitation in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(invitation.event.title).font(.headline)
                        Text(invitation.when).font(.subheadline)
                        if let location = invitation.event.location, !location.isEmpty {
                            Label(location, systemImage: "mappin.and.ellipse").font(.subheadline)
                        }
                        Text("From \(invitation.organizerName) (\(invitation.organizerEmail))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        AnswerButtons(reply: invitation.reply, isBusy: invitations.answering != nil) { reply in
                            Task {
                                await invitations.answer(invitation.id, reply)
                                await events.pullChanges()
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Invitations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await invitations.reload() }
        }
    }
}

/// Over the bottom of the calendar while an invitation waits for an answer.
struct InvitationsBanner: View {
    @EnvironmentObject var invitations: InvitationsService
    @State private var showing = false

    static func title(_ waiting: [Invitation]) -> String {
        waiting.count == 1 ? "\(waiting[0].organizerName) invited you to \(waiting[0].event.title)"
                           : "\(waiting.count) invitations to answer"
    }

    var body: some View {
        let waiting = invitations.waiting
        Group {
            if !waiting.isEmpty {
                Button { showing = true } label: {
                    HStack {
                        Label(Self.title(waiting), systemImage: "envelope.badge").lineLimitUnlessLarge(1)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.vertical, 10)
                    .padding(.horizontal)
                    .background(.bar)
                }
                .accessibilityIdentifier("invitationsBanner")
            }
        }
        // On the group, which stays when the last invitation is answered, so the list does too.
        .background(Color.clear.sheet(isPresented: $showing) { InvitationsView() })
    }
}
