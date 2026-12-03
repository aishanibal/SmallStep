import SwiftUI

/// Hidden screen (long press the title on Home). Shows what Source A is being told, so you can check
/// that the history summary changes as outcomes are logged. Not part of the participant experience.
struct DeveloperView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var info: DevInfo?
    @State private var message: String?
    @State private var loading = false
    @State private var confirmLeave = false

    var body: some View {
        NavigationStack {
            ScreenScroll {
                Text("For the study team. Participants don't need this.").ssSecondaryText()

                studySection

                if loading && info == nil { ProgressView().tint(Color.ssSage) }
                if let message { Text(message).ssBodyText().softCard(tint: .ssTaupeSoft) }

                if let info {
                    block("History summary, as of now", info.historySummaryNow.map { "• \($0)" }.joined(separator: "\n"))

                    if let last = info.last {
                        block("Last Source A request",
                              "Sent \(Self.display(last.setCreatedAt))\n" +
                              "Result: \(last.status == "model" ? "model answered" : "rule-based fallback")" +
                              (last.model.map { "\nModel: \($0)" } ?? "") +
                              (last.error.map { "\nError: \($0)" } ?? ""))
                        if let used = last.historySummaryUsed { block("History summary used in that request", used) }
                        if let prompt = last.prompt { block("Prompt sent to the model", prompt) }
                    } else {
                        block("Last Source A request", "None yet. Ask for ideas once, then come back.")
                    }
                }

                Button(action: { Task { await load() } }) {
                    if loading { ProgressView().tint(Color.ssOnSage) } else { Text("Refresh") }
                }
                .buttonStyle(PrimaryButtonStyle()).disabled(loading)
            }
            .navigationTitle("Developer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
            .task { await load() }
            .confirmationDialog("End study mode for this account?", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("End study mode", role: .destructive) { Task { await leave() } }
            } message: {
                Text("Reminders go back to this person's own settings. The study team can re-enroll them with study_enroll.")
            }
        }
    }

    @ViewBuilder private var studySection: some View {
        let zone = model.profile?.timezone.flatMap(TimeZone.init(identifier:)) ?? .current
        if let study = model.study {
            let today = study.condition(at: Date(), timeZone: zone)
            let plan = study.dayPlan.enumerated().map { "\($0.offset + 1) \($0.element)" }.joined(separator: " · ")
            let gaps = NotificationScheduler.shared.studyOpportunities.sorted { $0.start < $1.start }
            let lines = gaps.suffix(8).map { o in
                "\(o.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())) · \(o.minutes) min · \(o.source) · day \(o.studyDay) \(o.condition.rawValue) · \(o.nudge)"
                    + (o.uploaded ? " · sent" : "")
            }
            block("Study",
                  "\(study.label), day 1 = \(study.startDate)\n" +
                  "Today: " + (today.map { "day \(study.dayNumber(at: Date(), timeZone: zone) ?? 0), \($0.rawValue)" } ?? "not in the study") +
                  (study.endedAt.map { "\nEnded \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "") +
                  "\nPlan: \(plan)\n\nEligible gaps on this phone (latest 8):\n" +
                  (lines.isEmpty ? "None yet. Add a calendar or usual free times." : lines.joined(separator: "\n")))
            if study.endedAt == nil {
                Button("End study mode for this account") { confirmLeave = true }.buttonStyle(QuietButtonStyle())
            }
        } else {
            block("Study", "Not enrolled. Normal mode.\nEnroll in the SQL editor: select study_enroll('<email>', 'P01');")
        }
    }

    private func leave() async {
        do { try await model.leaveStudy() } catch { message = "Couldn't end study mode: \(error.localizedDescription)" }
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).ssHeadingText()
            Text(text)
                .font(.system(.footnote, design: .monospaced)).foregroundStyle(Color.ssText).lineSpacing(4)
                .textSelection(.enabled)
        }
        .softCard()
    }

    private static func display(_ iso: String) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = f.date(from: iso) ?? { f.formatOptions = [.withInternetDateTime]; return f.date(from: iso) }()
        return date?.formatted(date: .abbreviated, time: .standard) ?? iso
    }

    private func load() async {
        guard let backend = model.backend else { return }
        loading = true; message = nil
        defer { loading = false }
        do { info = try await backend.devInfo() }
        catch { message = "Couldn't load developer info: \(error.localizedDescription)" }
    }
}
