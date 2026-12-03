import Foundation
import WatchConnectivity

/// Watch side of WatchConnectivity. Keeps a phone-built snapshot, schedules wrist-local notifications,
/// and sends Done / Skip / Snooze / refresh to the phone.
/// Uses ObservableObject (not @Observable) for watchOS 7–8.
@MainActor
final class WatchModel: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var snapshot = WatchSnapshot.empty
    @Published private(set) var reachable = false
    @Published private(set) var busy = false
    @Published private(set) var notificationsAllowed = false
    @Published var message: String?
    /// Skip reason sheet for a notification Skip action (outcome id).
    @Published var skipForNotification: UUID?
    /// Suggestions from the phone for a break the student asked about on the wrist.
    @Published private(set) var offer: WatchOffer?
    /// "I agree" was tapped on this Watch. Nothing is sent to the phone before that.
    @Published private(set) var consented = UserDefaults.standard.bool(forKey: "consentAccepted")

    func acceptConsent() {
        UserDefaults.standard.set(true, forKey: "consentAccepted")
        consented = true
    }

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    func start() {
        WatchNotifications.shared.start()
        WatchNotifications.shared.onOutcomeAction = { [weak self] id, command in
            Task { @MainActor in self?.handleNotificationAction(outcomeId: id, command: command) }
        }
        WatchNotifications.shared.onWindowTap = { [weak self] nudge in
            Task { @MainActor in
                self?.message = "\(nudge.label). Pick a length for ideas."
            }
        }

        guard let session else {
            message = "WatchConnectivity isn't available."
            return
        }
        session.delegate = self
        session.activate()
        apply(context: session.receivedApplicationContext)
        Task {
            notificationsAllowed = await WatchNotifications.shared.requestPermission()
            await WatchNotifications.shared.sync(from: snapshot)
        }
    }

    func refresh() {
        Task { await send(WatchRequest(command: .refresh)) }
    }

    func findBreak(minutes: Int) {
        Task { await send(WatchRequest(command: .suggest, minutes: minutes)) }
    }

    func otherIdeas() {
        guard let offer else { return }
        Task { await send(WatchRequest(command: .another, setId: offer.setId, gapId: offer.gapId)) }
    }

    func choose(_ card: WatchCard) {
        guard let offer else { return }
        Task { await send(WatchRequest(command: .choose, setId: offer.setId, suggestionId: card.id)) }
    }

    func dismissOffer() {
        offer = nil
    }

    func markDone(outcomeId: UUID? = nil) {
        guard let id = outcomeId ?? snapshot.pending?.outcomeId else { return }
        Task { await send(WatchRequest(command: .done, outcomeId: id)) }
    }

    func markSkip(reason: String, outcomeId: UUID? = nil) {
        guard let id = outcomeId ?? snapshot.pending?.outcomeId else { return }
        Task { await send(WatchRequest(command: .skip, outcomeId: id, skipReason: reason)) }
    }

    func snooze(outcomeId: UUID? = nil) {
        guard let id = outcomeId ?? snapshot.pending?.outcomeId else { return }
        Task { await send(WatchRequest(command: .snooze, outcomeId: id)) }
    }

    private func handleNotificationAction(outcomeId: UUID, command: WatchCommand) {
        switch command {
        case .done: markDone(outcomeId: outcomeId)
        case .skip: skipForNotification = outcomeId
        case .snooze: snooze(outcomeId: outcomeId)
        case .refresh: refresh()
        case .suggest, .another, .choose: break
        }
    }

    private func send(_ request: WatchRequest) async {
        guard let session, session.activationState == .activated else {
            message = "Open SmallStep on iPhone."
            return
        }
        guard let data = try? JSONEncoder().encode(request),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        let needsPhoneNow: Bool = switch request.command {
        case .suggest, .another, .choose: true
        default: false
        }
        if needsPhoneNow && !session.isReachable {
            message = "Keep your iPhone nearby to get ideas."
            return
        }

        busy = true
        message = nil
        defer { busy = false }

        if session.isReachable {
            do {
                let reply = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                    session.sendMessage(dict, replyHandler: { cont.resume(returning: $0) },
                                        errorHandler: { cont.resume(throwing: $0) })
                }
                apply(reply: reply, for: request.command)
            } catch {
                message = "Couldn't reach iPhone. Try again."
            }
        } else {
            session.transferUserInfo(dict)
            message = "Sent. It'll sync when iPhone is nearby."
            if request.command == .done || request.command == .skip {
                snapshot.pending = nil
                await WatchNotifications.shared.sync(from: snapshot)
            }
        }
    }

    private func apply(reply: [String: Any], for command: WatchCommand) {
        guard let data = try? JSONSerialization.data(withJSONObject: reply),
              let parsed = try? JSONDecoder().decode(WatchReply.self, from: data) else {
            message = "Unexpected reply from iPhone."
            return
        }
        if let snap = parsed.snapshot {
            snapshot = snap
            Task { await WatchNotifications.shared.sync(from: snap) }
        }
        switch command {
        case .suggest, .another:
            if parsed.ok, let newOffer = parsed.offer { offer = newOffer }
        case .choose:
            if parsed.ok { offer = nil }
        default:
            break
        }
        message = parsed.ok ? nil : (parsed.message ?? "That didn't work.")
    }

    private func apply(context: [String: Any]) {
        guard !context.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: context),
              let snap = try? JSONDecoder().decode(WatchSnapshot.self, from: data) else { return }
        snapshot = snap
        Task { await WatchNotifications.shared.sync(from: snap) }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in
            reachable = session.isReachable
            apply(context: session.receivedApplicationContext)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in reachable = session.isReachable }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in apply(context: applicationContext) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in apply(context: message) }
    }
}
