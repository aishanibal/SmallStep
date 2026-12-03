import SwiftUI

/// What this participant has already logged. The suggestion source is never shown.
struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @State private var entries: [HistoryEntry] = []
    @State private var message: String?
    @State private var loaded = false

    var body: some View {
        ScreenScroll {
            VStack(alignment: .leading, spacing: 12) {
                Text("History").font(.ssTitle).foregroundStyle(Color.ssText).accessibilityAddTraits(.isHeader)
                Text("What you have chosen and how it went. Tap one that's still open to log it.").ssBodyText()
            }

            if let message {
                Text(message).ssBodyText().softCard(tint: .ssTaupeSoft)
            } else if loaded && entries.isEmpty {
                Text("Nothing logged yet.").ssBodyText().softCard()
            } else {
                VStack(spacing: 16) {
                    ForEach(entries) { entry in
                        if let card = entry.openCard {
                            Button {
                                navigator.path.append(.outcome(.init(outcomeId: entry.id, card: card, start: .followUp)))
                            } label: {
                                row(entry, open: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Double tap to mark it done or skipped")
                        } else {
                            row(entry, open: false)
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func row(_ entry: HistoryEntry, open: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.title).font(.ssCardTitle).foregroundStyle(Color.ssText)
                Text(open ? "\(line(for: entry)) · Tap to log" : line(for: entry)).ssSecondaryText()
            }
            Spacer(minLength: 0)
            if open {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.ssTextSecondary).accessibilityHidden(true)
            }
        }
        .softCard(tint: open ? .ssTaupeSoft : .ssSurface)
        .accessibilityElement(children: .combine)
    }

    private func line(for entry: HistoryEntry) -> String {
        let when = entry.at.formatted(date: .abbreviated, time: .shortened)
        if let detail = entry.detail, !detail.isEmpty { return "\(entry.status) · \(detail) · \(when)" }
        return "\(entry.status) · \(when)"
    }

    private func load() async {
        do {
            entries = try await model.loadHistory()
            message = nil
        } catch {
            message = "History didn't load. Please try again."
        }
        loaded = true
    }
}
