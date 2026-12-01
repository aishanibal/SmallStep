import Foundation

/// Payloads shared by the iPhone app and the Watch companion over WatchConnectivity.
/// The Watch never talks to Supabase; the phone is signed in and does the network work.
/// Reminder fire times are included so the Watch can schedule its own local notifications
/// (iPhone mirroring only shows on the wrist when the phone is locked).

struct WatchPending: Codable, Equatable, Hashable {
    var outcomeId: UUID
    var title: String
    var durationMin: Int
    /// When the Watch (and phone) should ask "How did it go?". Nil = already due / show in-app only.
    var fireDate: Date?
    var snoozes: Int

    init(outcomeId: UUID, title: String, durationMin: Int, fireDate: Date? = nil, snoozes: Int = 0) {
        self.outcomeId = outcomeId; self.title = title; self.durationMin = durationMin
        self.fireDate = fireDate; self.snoozes = snoozes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outcomeId = try c.decode(UUID.self, forKey: .outcomeId)
        title = try c.decode(String.self, forKey: .title)
        durationMin = try c.decode(Int.self, forKey: .durationMin)
        fireDate = try c.decodeIfPresent(Date.self, forKey: .fireDate)
        snoozes = try c.decodeIfPresent(Int.self, forKey: .snoozes) ?? 0
    }
}

struct WatchWindowNudge: Codable, Equatable, Hashable, Identifiable {
    var windowId: UUID
    var start: Date
    var minutes: Int
    var label: String
    var id: String { "\(windowId.uuidString)-\(Int(start.timeIntervalSince1970))" }
}

struct WatchProgressLine: Codable, Equatable, Identifiable, Hashable {
    var id: String
    var title: String
    var summary: String
}

/// Snapshot the phone pushes whenever pending work, reminders, or weekly progress change.
struct WatchSnapshot: Codable, Equatable {
    var signedIn: Bool
    var remindersEnabled: Bool
    var pending: WatchPending?
    /// Upcoming free-time nudges the Watch should schedule locally.
    var windowNudges: [WatchWindowNudge]
    var weekly: [WatchProgressLine]
    /// Short line such as "Mon 2:00 · 30 min", if a free-time window is coming up.
    var nextWindow: String?

    static let empty = WatchSnapshot(
        signedIn: false, remindersEnabled: false, pending: nil, windowNudges: [], weekly: [], nextWindow: nil)

    /// Kept for older phones that pushed without the new fields.
    init(signedIn: Bool, remindersEnabled: Bool = true, pending: WatchPending?,
         windowNudges: [WatchWindowNudge] = [], weekly: [WatchProgressLine], nextWindow: String?) {
        self.signedIn = signedIn
        self.remindersEnabled = remindersEnabled
        self.pending = pending
        self.windowNudges = windowNudges
        self.weekly = weekly
        self.nextWindow = nextWindow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signedIn = try c.decode(Bool.self, forKey: .signedIn)
        remindersEnabled = try c.decodeIfPresent(Bool.self, forKey: .remindersEnabled) ?? true
        pending = try c.decodeIfPresent(WatchPending.self, forKey: .pending)
        windowNudges = try c.decodeIfPresent([WatchWindowNudge].self, forKey: .windowNudges) ?? []
        weekly = try c.decode([WatchProgressLine].self, forKey: .weekly)
        nextWindow = try c.decodeIfPresent(String.self, forKey: .nextWindow)
    }
}

/// One suggestion card as shown on the wrist.
struct WatchCard: Codable, Equatable, Hashable, Identifiable {
    var id: UUID
    var title: String
    var detail: String
    var durationMin: Int
}

/// Suggestions the phone fetched for a gap the Watch asked about.
struct WatchOffer: Codable, Equatable {
    var setId: UUID
    var gapId: UUID
    var minutes: Int
    var cards: [WatchCard]
}

/// Commands the Watch sends to the phone.
enum WatchCommand: String, Codable {
    case refresh
    case done
    case skip
    case snooze
    /// Save a gap starting now and fetch suggestions (`minutes`).
    case suggest
    /// Turn down the current set and fetch new ideas for the same gap (`setId`, `gapId`).
    case another
    /// Pick a card (`setId`, `suggestionId`); the phone records it and schedules the reminder.
    case choose
}

struct WatchRequest: Codable, Equatable {
    var command: WatchCommand
    var outcomeId: UUID?
    /// Required when command is `.skip`.
    var skipReason: String?
    var minutes: Int?
    var setId: UUID?
    var gapId: UUID?
    var suggestionId: UUID?
}

struct WatchReply: Codable, Equatable {
    var ok: Bool
    var message: String?
    var snapshot: WatchSnapshot?
    /// Set for `.suggest` and `.another`.
    var offer: WatchOffer?
}

enum WatchBreakLength {
    static let options = [10, 20, 30]
}

enum WatchSkipReason {
    static let all: [(id: String, label: String)] = [
        ("no_energy", "No energy"),
        ("ran_out_of_time", "No time"),
        ("changed_my_mind", "Changed mind"),
        ("wrong_place", "Wrong place"),
        ("something_else", "Other"),
    ]
}

/// Same category ids as the iPhone NotificationScheduler, so mirrored and Watch-local alerts share actions.
enum WatchNotify {
    static let outcomeCategory = "OUTCOME"
    static let outcomeLastCategory = "OUTCOME_NO_SNOOZE"
    static let windowCategory = "WINDOW"
    enum Action { static let done = "DONE", skip = "SKIP", snooze = "SNOOZE" }
    static let snoozeMinutes = 15
    static let maxSnoozes = 3
}
