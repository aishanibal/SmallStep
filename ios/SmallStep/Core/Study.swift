import CryptoKit
import Foundation

/// What a study day is. Outside the study there is no condition at all.
enum StudyCondition: String, Codable, Equatable {
    case setup, on, off
}

/// The participant's row in study_enrollments. Written only by the study team; the app just reads it.
struct StudyEnrollment: Codable, Equatable {
    let label: String
    /// Study day 1, "yyyy-MM-dd" in the participant's time zone.
    let startDate: String
    /// One entry per day: "setup", "on" or "off".
    let dayPlan: [String]
    let endedAt: Date?

    enum CodingKeys: String, CodingKey { case label, startDate = "start_date", dayPlan = "day_plan", endedAt = "ended_at" }

    static let days = 7

    private func calendar(_ zone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal
    }

    /// Midnight starting day 1, in the participant's time zone.
    func firstDay(timeZone: TimeZone) -> Date? {
        let parts = startDate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar(timeZone).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// 1 on the start date, 0 the day before, 8 the day after the study. Nil if the date can't be read.
    func dayNumber(at date: Date, timeZone: TimeZone) -> Int? {
        guard let first = firstDay(timeZone: timeZone) else { return nil }
        let cal = calendar(timeZone)
        return cal.dateComponents([.day], from: first, to: cal.startOfDay(for: date)).day.map { $0 + 1 }
    }

    /// Nil when this moment is outside the study: stopped, before day 1, or after day 7.
    func condition(at date: Date, timeZone: TimeZone) -> StudyCondition? {
        if let endedAt, date >= endedAt { return nil }
        guard let n = dayNumber(at: date, timeZone: timeZone), (1...Self.days).contains(n), n <= dayPlan.count else { return nil }
        return StudyCondition(rawValue: dayPlan[n - 1])
    }

    func isActive(at date: Date, timeZone: TimeZone) -> Bool { condition(at: date, timeZone: timeZone) != nil }

    /// The last day of the study (for "until …" on the Reminders screen).
    func lastDay(timeZone: TimeZone) -> Date? {
        firstDay(timeZone: timeZone).flatMap { calendar(timeZone).date(byAdding: .day, value: Self.days - 1, to: $0) }
    }
}

/// Everything the phone needs to plan the study's eligible gaps without asking the server, so Snooze and
/// a cold launch from a notification can rebuild the schedule.
struct StudyInputs: Codable, Equatable {
    var enrollment: StudyEnrollment
    var wake: Int               // minutes after midnight
    var bedtime: Int
    var transitionMin: Int
}

/// An eligible gap: a chance for a break that the study counts, nudge or not.
struct StudyOpportunity: Codable, Equatable, Identifiable {
    let id: UUID
    let start: Date
    let minutes: Int
    let usableMin: Int
    let source: String          // "calendar" or "window"
    let windowId: UUID?
    let studyDay: Int
    let condition: StudyCondition
    let nudge: String           // "scheduled", "withheld" or "suppressed"
    let nudgeDetail: String?

    var uploaded = false
    var opened = false          // the student tapped the nudge
    var engaged = false         // the student asked for ideas during this gap
    var asked = false           // "Missed the nudge?" was answered or put away
    var deliveredLogged = false

    var end: Date { start.addingTimeInterval(Double(minutes) * 60) }

    var insert: StudyOpportunityInsert {
        StudyOpportunityInsert(id: id, startTime: start, minutes: minutes, usableMin: usableMin, source: source,
                               windowId: windowId, nudge: nudge, nudgeDetail: nudgeDetail)
    }
}

/// A row for study_opportunities. The server adds the study day and condition itself.
struct StudyOpportunityInsert: Encodable, Equatable {
    let id: UUID
    let startTime: Date
    let minutes: Int
    let usableMin: Int
    let source: String
    let windowId: UUID?
    let nudge: String
    let nudgeDetail: String?
    enum CodingKeys: String, CodingKey {
        case id, minutes, source, nudge
        case startTime = "start_time", usableMin = "usable_min", windowId = "window_id", nudgeDetail = "nudge_detail"
    }

    /// Nulls included, so every row in a batch has the same columns.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startTime, forKey: .startTime)
        try c.encode(minutes, forKey: .minutes)
        try c.encode(usableMin, forKey: .usableMin)
        try c.encode(source, forKey: .source)
        try c.encode(windowId, forKey: .windowId)
        try c.encode(nudge, forKey: .nudge)
        try c.encode(nudgeDetail, forKey: .nudgeDetail)
    }
}

/// A free stretch that might count as an eligible gap.
struct OpportunityCandidate: Equatable {
    let start: Date
    let minutes: Int
    let source: String
    let windowId: UUID?
    var end: Date { start.addingTimeInterval(Double(minutes) * 60) }
}

/// Pure rules for the study's eligible gaps. No notification or network code here, so all of it is unit-tested.
enum StudyRules {
    /// Usable minutes (the gap minus transition time) must fall in this range. Same rule as the Sprint 4 study.
    static let usableRange = 10...30
    static let perDay = 2
    /// How far ahead nudges are set. Opening the app tops them up.
    static let daysAhead = 7
    /// A request this long before a gap starts still counts toward it (same rule as export_opportunities).
    static let leadMinutes = 10
    /// During the study the student's daily limit is replaced by this, so logging reminders behave the same for
    /// everyone on "on" days. Nudges are already limited to `perDay`.
    static let outcomeReminderCap = 5

    /// Whether a pick made at `date` gets a logging reminder ("How did it go?"). In the study, "on" days and day 1
    /// (setup) do; "off" days send no reminders of any kind. Outside the study the student's own settings decide.
    static func sendsLoggingReminder(_ enrollment: StudyEnrollment?, at date: Date, timeZone: TimeZone) -> Bool {
        guard let condition = enrollment?.condition(at: date, timeZone: timeZone) else { return true }
        return condition != .off
    }
    /// How long after a missed nudge the Home screen may ask about it.
    static let askWithinHours = 24

    static let missedReasons: [(String, String)] = [
        ("busy", "I was busy"), ("bad_timing", "Bad timing"), ("didnt_want", "Didn't want a break"),
        ("didnt_see", "Didn't see it"),
    ]

    /// Free stretches from the uploaded calendar and the student's usual free times, earliest first.
    /// Only ones that start after `now`.
    static func candidates(busy: [BusyInterval]?, windows: [ReminderWindow], inputs: StudyInputs,
                           settings: ReminderSettings, now: Date) -> [OpportunityCandidate] {
        var out: [OpportunityCandidate] = []
        if let busy {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = settings.timeZone
            let today = cal.startOfDay(for: now)
            for offset in 0..<daysAhead {
                guard let day = cal.date(byAdding: .day, value: offset, to: today) else { continue }
                for gap in GapFinder.freeGaps(busy: busy, dayStart: day, wake: inputs.wake, bedtime: inputs.bedtime,
                                              timeZone: settings.timeZone, now: now) {
                    out.append(OpportunityCandidate(start: gap.start, minutes: gap.minutes, source: "calendar", windowId: nil))
                }
            }
        }
        for o in ReminderRules.occurrences(windows, settings: settings, now: now) {
            out.append(OpportunityCandidate(start: o.start, minutes: o.minutes, source: "window", windowId: o.windowId))
        }
        return out.filter { $0.start > now }
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.source < $1.source }   // calendar before window
    }

    static func usable(_ c: OpportunityCandidate, _ inputs: StudyInputs) -> Int { c.minutes - inputs.transitionMin }

    /// 10–30 usable minutes, all of it awake and outside quiet hours.
    static func isEligible(_ c: OpportunityCandidate, inputs: StudyInputs, settings: ReminderSettings) -> Bool {
        guard usableRange.contains(usable(c, inputs)) else { return false }
        let last = c.end.addingTimeInterval(-60)
        for moment in [c.start, last] {
            if ReminderRules.outOfQuietHours(moment, settings) != moment { return false }
            if !isAwake(moment, inputs: inputs, timeZone: settings.timeZone) { return false }
        }
        return true
    }

    static func isAwake(_ date: Date, inputs: StudyInputs, timeZone: TimeZone) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let minute = Int(date.timeIntervalSince(cal.startOfDay(for: date)) / 60)
        let (wake, bed) = (inputs.wake, inputs.bedtime)
        if wake == bed { return true }
        return bed > wake ? (minute >= wake && minute < bed) : (minute >= wake || minute < bed)
    }

    /// Picks the eligible gaps still to come: the earliest ones, at most `perDay` per day counting gaps that
    /// already started (`frozen`), never overlapping. Each gets what happens at its start: a nudge on an
    /// "on" or "setup" day (or "suppressed" without permission), nothing on "off" days.
    static func plan(candidates: [OpportunityCandidate], frozen: [StudyOpportunity], inputs: StudyInputs,
                     settings: ReminderSettings, authorized: Bool) -> [StudyOpportunity] {
        let zone = settings.timeZone
        let enrollment = inputs.enrollment
        var taken: [(start: Date, end: Date)] = frozen.map { ($0.start, $0.end) }
        var perDayCount: [Int: Int] = [:]
        for f in frozen { perDayCount[f.studyDay, default: 0] += 1 }

        var out: [StudyOpportunity] = []
        for c in candidates {
            guard let condition = enrollment.condition(at: c.start, timeZone: zone),
                  let day = enrollment.dayNumber(at: c.start, timeZone: zone),
                  perDayCount[day, default: 0] < perDay,
                  isEligible(c, inputs: inputs, settings: settings),
                  !taken.contains(where: { c.start < $0.end && $0.start < c.end }) else { continue }
            // Day 1 (setup) sends reminders like an "on" day, so participants see them while they learn the app.
            let (nudge, detail): (String, String?) = switch condition {
            case .on, .setup: authorized ? ("scheduled", nil) : ("suppressed", "no_permission")
            case .off: ("withheld", nil)
            }
            out.append(StudyOpportunity(
                id: opportunityID(label: enrollment.label, source: c.source, start: c.start),
                start: c.start, minutes: c.minutes, usableMin: usable(c, inputs), source: c.source, windowId: c.windowId,
                studyDay: day, condition: condition, nudge: nudge, nudgeDetail: detail))
            taken.append((c.start, c.end))
            perDayCount[day, default: 0] += 1
        }
        return out
    }

    /// The same gap always gets the same id, so a resend or reinstall can't record it twice.
    static func opportunityID(label: String, source: String, start: Date) -> UUID {
        let key = "\(label)|\(source)|\(Int(start.timeIntervalSince1970))"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50     // version 5 style (name-based)
        bytes[8] = (bytes[8] & 0x3F) | 0x80     // RFC 4122 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The gap a request made at `now` belongs to: from `leadMinutes` before it starts until it ends.
    static func containing(_ now: Date, in ledger: [StudyOpportunity]) -> StudyOpportunity? {
        ledger.first { now >= $0.start.addingTimeInterval(-Double(leadMinutes) * 60) && now < $0.end }
    }

    /// The most recent nudge that went unanswered: sent, over, not tapped, no request during it, not yet asked.
    static func missedNudge(in ledger: [StudyOpportunity], now: Date) -> StudyOpportunity? {
        ledger.filter {
            $0.nudge == "scheduled" && !$0.opened && !$0.engaged && !$0.asked
                && $0.end <= now && now.timeIntervalSince($0.end) < Double(askWithinHours) * 3600
        }
        .max { $0.start < $1.start }
    }
}
