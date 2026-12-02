import SwiftUI

/// Wrist subset: get ideas for a break starting now, pick one, log it Done / Skip,
/// local reminders, weekly glance. Setup, calendars, and reminder settings stay on iPhone.
struct WatchRootView: View {
    @ObservedObject var model: WatchModel
    @State private var showSkip = false

    /// Shown once on this Watch.
    private var consent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Before you start").font(.headline)
            Text("SmallStep saves the ideas you pick and whether you did them, through your iPhone.")
                .font(.caption)
            Button("I agree") { model.acceptConsent() }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let message = model.message {
                        Text(message).font(.caption2).foregroundColor(.secondary)
                    }

                    if !model.notificationsAllowed {
                        Text("Turn on notifications for SmallStep on Apple Watch in Settings so reminders reach your wrist.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    if !model.consented {
                        consent
                    } else if !model.snapshot.signedIn && model.snapshot.pending == nil {
                        Text("SmallStep").font(.headline)
                        Text("Sign in on iPhone to use the Watch.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if let pending = model.snapshot.pending {
                        pendingCard(pending)
                    } else if let offer = model.offer {
                        offerList(offer)
                    } else {
                        findBreak
                    }

                    if model.consented, let next = model.snapshot.nextWindow {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Next free time").font(.caption2).foregroundColor(.secondary)
                            Text(next).font(.caption)
                            Text("You'll get a nudge then.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    if model.consented && !model.snapshot.weekly.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("This week").font(.caption2).foregroundColor(.secondary)
                            ForEach(model.snapshot.weekly.prefix(4)) { line in
                                HStack {
                                    Text(line.title).font(.caption).lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(line.summary).font(.caption2).foregroundColor(.secondary)
                                }
                            }
                        }
                    }

                    if model.consented {
                        Button("Refresh") { model.refresh() }
                            .disabled(model.busy)
                    }
                }
                .padding(.horizontal, 4)
            }
            .navigationTitle("SmallStep")
            .sheet(isPresented: $showSkip) {
                SkipSheet { reason in
                    showSkip = false
                    model.markSkip(reason: reason)
                }
            }
            .sheet(item: Binding(
                get: { model.skipForNotification.map(SkipTarget.init) },
                set: { model.skipForNotification = $0?.id }
            )) { target in
                SkipSheet { reason in
                    model.skipForNotification = nil
                    model.markSkip(reason: reason, outcomeId: target.id)
                }
            }
        }
        .onAppear { model.start() }
    }

    private var findBreak: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Free right now?").font(.headline)
            Text("Pick how long you have.").font(.caption2).foregroundColor(.secondary)
            if model.busy {
                HStack(spacing: 6) {
                    ProgressView()
                    Text("Getting ideas…").font(.caption2).foregroundColor(.secondary)
                }
            } else {
                ForEach(WatchBreakLength.options, id: \.self) { minutes in
                    Button("\(minutes) min") { model.findBreak(minutes: minutes) }
                }
            }
        }
    }

    private func offerList(_ offer: WatchOffer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ideas for \(offer.minutes) min").font(.caption2).foregroundColor(.secondary)
            ForEach(offer.cards) { card in
                Button {
                    model.choose(card)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title).font(.headline).lineLimit(2)
                        Text("\(card.durationMin) min").font(.caption2).foregroundColor(.secondary)
                        Text(card.detail).font(.caption2).foregroundColor(.secondary).lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.busy)
            }
            if model.busy {
                ProgressView()
            } else {
                Button("Other ideas") { model.otherIdeas() }
                Button("Cancel") { model.dismissOffer() }
                    .foregroundColor(.secondary)
            }
        }
    }

    private func pendingCard(_ pending: WatchPending) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Log your break").font(.caption2).foregroundColor(.secondary)
            Text(pending.title).font(.headline)
            Text("\(pending.durationMin) min").font(.caption).foregroundColor(.secondary)
            if let fire = pending.fireDate, fire > Date() {
                Text("Reminder \(Self.timeString(fire))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Button {
                model.markDone()
            } label: {
                if model.busy { ProgressView() } else { Text("Done") }
            }
            .disabled(model.busy)

            Button("Skip") { showSkip = true }
                .disabled(model.busy)

            Button("Snooze \(WatchNotify.snoozeMinutes) min") { model.snooze() }
                .disabled(model.busy)
        }
    }

    private static func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: date)
    }
}

private struct SkipTarget: Identifiable {
    let id: UUID
}

private struct SkipSheet: View {
    let onPick: (String) -> Void

    var body: some View {
        List {
            ForEach(WatchSkipReason.all, id: \.id) { reason in
                Button(reason.label) { onPick(reason.id) }
            }
        }
        .navigationTitle("Why skip?")
    }
}
