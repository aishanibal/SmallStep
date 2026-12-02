import Foundation
import WatchConnectivity

/// Phone side of the Watch companion. Pushes a snapshot (including reminder fire times) and handles
/// Done / Skip / Snooze / refresh from the wrist.
@MainActor
final class WatchPhoneBridge: NSObject, WCSessionDelegate {
    static let shared = WatchPhoneBridge()

    weak var model: AppModel?

    /// The last set offered on the wrist; `.choose` needs the full card and the gap start to schedule the reminder.
    private var offered: (set: SuggestionSet, gapID: UUID, start: Date, minutes: Int)?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    func activate(model: AppModel) {
        self.model = model
        guard let session else { return }
        session.delegate = self
        session.activate()
        push(from: model)
    }

    func push(from model: AppModel? = nil) {
        let model = model ?? self.model
        guard let model, let session, session.activationState == .activated else { return }
        // No Watch app installed yet (or Watch unpaired): skip quietly. Xcode must install the
        // companion once; the Watch app's INSTALL button does not work for development builds.
        guard session.isWatchAppInstalled else { return }
        let snapshot = Self.snapshot(from: model)
        guard let data = try? JSONEncoder().encode(snapshot),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        try? session.updateApplicationContext(dict)
        if session.isReachable {
            session.sendMessage(dict, replyHandler: nil, errorHandler: { _ in })
        }
    }

    static func snapshot(from model: AppModel) -> WatchSnapshot {
        let now = Date()
        let settings = model.reminderSettings
        let plan = model.pending.flatMap { NotificationScheduler.shared.plan(for: $0.outcomeId) }
        let pending = model.pending.map {
            WatchPending(
                outcomeId: $0.outcomeId,
                title: $0.card.title,
                durationMin: $0.card.durationMin,
                fireDate: plan?.fireDate,
                snoozes: plan?.snoozes ?? 0
            )
        }
        let weekly = (model.weekly ?? []).map {
            WatchProgressLine(id: $0.id, title: $0.title, summary: $0.summary)
        }
        let nudges = model.inStudy
            ? studyNudges(NotificationScheduler.shared.studyOpportunities, now: now)
            : regularNudges(model.windows, settings: settings, now: now)
        let signedIn: Bool = switch model.stage {
        case .signedOut, .starting, .consent, .configMissing: false
        default: true
        }
        return WatchSnapshot(
            signedIn: signedIn,
            // Study scheduling replaces the participant's normal reminder setting. Only opportunities
            // marked "scheduled" below reach the Watch; reminder-out days are withheld.
            remindersEnabled: model.inStudy || (settings.enabled && !settings.isPaused(at: now)),
            pending: pending,
            windowNudges: Array(nudges),
            weekly: weekly,
            nextWindow: nudges.first?.label
        )
    }

    static func studyNudges(_ opportunities: [StudyOpportunity], now: Date) -> [WatchWindowNudge] {
        opportunities
            .filter { $0.start > now && $0.nudge == "scheduled" }
            .sorted { $0.start < $1.start }
            .prefix(8)
            .map {
                WatchWindowNudge(
                    windowId: $0.id,
                    start: $0.start,
                    minutes: $0.minutes,
                    label: nudgeLabel(start: $0.start, minutes: $0.minutes)
                )
            }
    }

    private static func regularNudges(_ windows: [ReminderWindow], settings: ReminderSettings,
                                     now: Date) -> [WatchWindowNudge] {
        ReminderRules.occurrences(windows, settings: settings, now: now).prefix(8).map {
            WatchWindowNudge(
                windowId: $0.windowId,
                start: $0.start,
                minutes: $0.minutes,
                label: nudgeLabel(start: $0.start, minutes: $0.minutes)
            )
        }
    }

    private static func nudgeLabel(start: Date, minutes: Int) -> String {
        let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        let day = names[max(0, min(6, start.weekdayISO - 1))]
        let time = start.formatted(date: .omitted, time: .shortened)
        return "\(day) \(time) · \(minutes) min"
    }

    // MARK: Incoming from Watch

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            replyHandler(await handle(message))
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in _ = await handle(userInfo) }
    }

    private func handle(_ message: [String: Any]) async -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let request = try? JSONDecoder().decode(WatchRequest.self, from: data) else {
            return encode(WatchReply(ok: false, message: "Bad request.", snapshot: nil))
        }
        guard let model else {
            return encode(WatchReply(ok: false, message: "Open SmallStep on iPhone first.", snapshot: nil))
        }
        do {
            var offer: WatchOffer?
            switch request.command {
            case .suggest:
                let minutes = request.minutes ?? WatchBreakLength.options[0]
                let start = Date()
                let result = try await model.requestSuggestions(start: start, minutes: minutes, energy: nil)
                offered = (result.set, result.gapID, start, minutes)
                offer = try Self.offer(result.set, gapID: result.gapID, minutes: minutes)
            case .another:
                guard let setID = request.setId, let gapID = request.gapId, let current = offered,
                      current.gapID == gapID else { throw BackendError.server("Ask for a break again.") }
                let set = try await model.anotherSuggestions(setID: setID, gapID: gapID)
                offered = (set, gapID, current.start, current.minutes)
                offer = try Self.offer(set, gapID: gapID, minutes: current.minutes)
            case .choose:
                guard let backend = model.backend else { throw BackendError.notConfigured }
                guard let setID = request.setId, let suggestionID = request.suggestionId, let current = offered,
                      current.set.setId == setID,
                      let card = current.set.cards.first(where: { $0.id == suggestionID }) else {
                    throw BackendError.server("Those ideas expired. Ask for a break again.")
                }
                let outcomeID = try await backend.chooseSuggestion(setID: setID, suggestionID: suggestionID)
                offered = nil
                await model.planOutcomeReminder(outcomeId: outcomeID, card: card, gapStart: current.start)
            case .refresh:
                await model.refreshPending()
                await model.refreshWeekly()
                await model.syncReminders()
            case .done:
                guard let id = request.outcomeId else { throw BackendError.server("Missing outcome.") }
                try await resolve(outcomeId: id, completed: true, skipReason: nil, model: model)
            case .skip:
                guard let id = request.outcomeId else { throw BackendError.server("Missing outcome.") }
                try await resolve(outcomeId: id, completed: false,
                                  skipReason: request.skipReason ?? "something_else", model: model)
            case .snooze:
                guard let id = request.outcomeId else { throw BackendError.server("Missing outcome.") }
                await NotificationScheduler.shared.snooze(id)
                await model.syncReminders()
            }
            push(from: model)
            return encode(WatchReply(ok: true, message: nil, snapshot: Self.snapshot(from: model), offer: offer))
        } catch {
            return encode(WatchReply(ok: false, message: error.localizedDescription,
                                     snapshot: Self.snapshot(from: model)))
        }
    }

    private static func offer(_ set: SuggestionSet, gapID: UUID, minutes: Int) throws -> WatchOffer {
        guard let setID = set.setId, !set.cards.isEmpty else {
            throw BackendError.server("No ideas came back. Try again.")
        }
        let cards = set.cards.sorted { $0.position < $1.position }.map {
            WatchCard(id: $0.id, title: $0.title, detail: $0.description, durationMin: $0.durationMin)
        }
        return WatchOffer(setId: setID, gapId: gapID, minutes: minutes, cards: cards)
    }

    private func resolve(outcomeId: UUID, completed: Bool, skipReason: String?, model: AppModel) async throws {
        guard let backend = model.backend else { throw BackendError.notConfigured }
        guard try await backend.outcomeIsOpen(outcomeId) else {
            await model.refreshPending()
            return
        }
        try await backend.updateOutcome(outcomeId,
            OutcomeUpdate(completed: completed, skipReason: skipReason, via: "watch"))
        await model.outcomeResolved(outcomeId)
        await model.refreshPending()
        await model.refreshWeekly()
    }

    private func encode(_ reply: WatchReply) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(reply),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "message": "Could not encode reply."]
        }
        return dict
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in push() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in push() }
    }
}

private extension Date {
    var weekdayISO: Int {
        let cal = Calendar(identifier: .gregorian)
        return (cal.component(.weekday, from: self) + 5) % 7 + 1
    }
}
