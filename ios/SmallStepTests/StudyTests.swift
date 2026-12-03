import XCTest
@testable import SmallStep

final class StudyTests: XCTestCase {
    private let zone = TimeZone(identifier: "America/New_York")!

    /// A local New York time in November 2026 (16 = Monday).
    private func ny(_ hhmm: String, day: Int = 16) -> Date {
        ISO8601DateFormatter().date(from: "2026-11-\(String(format: "%02d", day))T\(hhmm):00-05:00")!
    }

    private let plan = ["setup", "on", "off", "off", "on", "on", "off"]

    private func enrollment(endedAt: Date? = nil) -> StudyEnrollment {
        StudyEnrollment(label: "P01", startDate: "2026-11-16", dayPlan: plan, endedAt: endedAt)
    }

    private func inputs(transition: Int = 5) -> StudyInputs {
        StudyInputs(enrollment: enrollment(), wake: 8 * 60, bedtime: 23 * 60, transitionMin: transition)
    }

    private var settings: ReminderSettings {
        ReminderSettings(enabled: true, dailyCap: 3, quietStart: 22 * 60, quietEnd: 7 * 60, timeZoneID: zone.identifier)
    }

    private func candidate(_ start: Date, _ minutes: Int, source: String = "calendar") -> OpportunityCandidate {
        OpportunityCandidate(start: start, minutes: minutes, source: source, windowId: nil)
    }

    // MARK: Days and conditions

    func testConditionFollowsThePlanInTheParticipantsTimeZone() {
        let e = enrollment()
        XCTAssertNil(e.condition(at: ny("23:59", day: 15), timeZone: zone), "before day 1")
        XCTAssertEqual(e.condition(at: ny("00:00", day: 16), timeZone: zone), .setup)
        XCTAssertEqual(e.condition(at: ny("12:00", day: 17), timeZone: zone), .on)
        XCTAssertEqual(e.condition(at: ny("23:59", day: 18), timeZone: zone), .off)
        XCTAssertEqual(e.condition(at: ny("12:00", day: 22), timeZone: zone), .off)
        XCTAssertNil(e.condition(at: ny("00:00", day: 23), timeZone: zone), "after day 7 the app is back to normal")
        XCTAssertEqual(e.dayNumber(at: ny("12:00", day: 19), timeZone: zone), 4)
        XCTAssertEqual(e.lastDay(timeZone: zone), ny("00:00", day: 22))
    }

    func testStoppingEndsTheStudyFromThatMoment() {
        let e = enrollment(endedAt: ny("15:00", day: 18))
        XCTAssertEqual(e.condition(at: ny("14:59", day: 18), timeZone: zone), .off)
        XCTAssertNil(e.condition(at: ny("15:00", day: 18), timeZone: zone))
        XCTAssertFalse(e.isActive(at: ny("12:00", day: 19), timeZone: zone))
    }

    func testEnrollmentDecodesFromTheServer() throws {
        let json = #"{"label":"P02","start_date":"2026-11-16","day_plan":["setup","off","on","on","off","off","on"],"ended_at":null}"#
        let e = try JSONDecoder().decode(StudyEnrollment.self, from: Data(json.utf8))
        XCTAssertEqual(e.label, "P02")
        XCTAssertEqual(e.condition(at: ny("12:00", day: 17), timeZone: zone), .off)
    }

    // MARK: Eligibility

    func testUsableMinutesAfterTransitionMustBeTenToThirty() {
        let i = inputs(transition: 5)
        XCTAssertFalse(StudyRules.isEligible(candidate(ny("14:00", day: 17), 14), inputs: i, settings: settings))   // 9 usable
        XCTAssertTrue(StudyRules.isEligible(candidate(ny("14:00", day: 17), 15), inputs: i, settings: settings))    // 10
        XCTAssertTrue(StudyRules.isEligible(candidate(ny("14:00", day: 17), 35), inputs: i, settings: settings))    // 30
        XCTAssertFalse(StudyRules.isEligible(candidate(ny("14:00", day: 17), 36), inputs: i, settings: settings))   // 31
    }

    func testGapsMustBeAwakeAndOutsideQuietHours() {
        let i = inputs()
        XCTAssertFalse(StudyRules.isEligible(candidate(ny("07:50", day: 17), 20), inputs: i, settings: settings), "before wake")
        XCTAssertFalse(StudyRules.isEligible(candidate(ny("21:50", day: 17), 20), inputs: i, settings: settings), "runs into quiet hours")
        XCTAssertTrue(StudyRules.isEligible(candidate(ny("21:30", day: 17), 30), inputs: i, settings: settings), "ends at 22:00")
    }

    // MARK: Planning

    func testAtMostTwoPerDayEarliestFirstAndNoOverlap() {
        let c = [candidate(ny("09:00", day: 17), 20), candidate(ny("09:10", day: 17), 20, source: "window"),
                 candidate(ny("11:00", day: 17), 20), candidate(ny("13:00", day: 17), 20),
                 candidate(ny("10:00", day: 18), 20)]
        let planned = StudyRules.plan(candidates: c, frozen: [], inputs: inputs(), settings: settings, authorized: true)
        XCTAssertEqual(planned.map(\.start), [ny("09:00", day: 17), ny("11:00", day: 17), ny("10:00", day: 18)])
        XCTAssertEqual(planned.map(\.usableMin), [15, 15, 15])
    }

    func testOnAndSetupDaysNudgeOffDaysOnlyRecord() {
        let c = [candidate(ny("10:00", day: 16), 20), candidate(ny("10:00", day: 17), 20), candidate(ny("10:00", day: 18), 20)]
        let planned = StudyRules.plan(candidates: c, frozen: [], inputs: inputs(), settings: settings, authorized: true)
        XCTAssertEqual(planned.map(\.condition), [.setup, .on, .off])
        XCTAssertEqual(planned.map(\.nudge), ["scheduled", "scheduled", "withheld"])
        XCTAssertEqual(planned.map(\.studyDay), [1, 2, 3])

        let noPermission = StudyRules.plan(candidates: [c[1]], frozen: [], inputs: inputs(), settings: settings, authorized: false)
        XCTAssertEqual(noPermission.first?.nudge, "suppressed")
        XCTAssertEqual(noPermission.first?.nudgeDetail, "no_permission")
    }

    func testGapsThatAlreadyStartedTakeTheirPlace() {
        let first = StudyRules.plan(candidates: [candidate(ny("09:00", day: 17), 20), candidate(ny("11:00", day: 17), 20)],
                                    frozen: [], inputs: inputs(), settings: settings, authorized: true)
        // Later that day the first two have started; a newly found gap can't make a third.
        let more = StudyRules.plan(candidates: [candidate(ny("15:00", day: 17), 20)], frozen: first,
                                   inputs: inputs(), settings: settings, authorized: true)
        XCTAssertTrue(more.isEmpty)
        // And nothing may overlap one that started.
        let overlap = StudyRules.plan(candidates: [candidate(ny("09:10", day: 17), 20)], frozen: [first[0]],
                                      inputs: inputs(), settings: settings, authorized: true)
        XCTAssertTrue(overlap.isEmpty)
    }

    func testNothingIsPlannedOutsideTheStudy() {
        let c = [candidate(ny("10:00", day: 15), 20), candidate(ny("10:00", day: 23), 20)]
        XCTAssertTrue(StudyRules.plan(candidates: c, frozen: [], inputs: inputs(), settings: settings, authorized: true).isEmpty)
    }

    func testCandidatesComeFromTheCalendarAndUsualFreeTimes() {
        // Busy 9-10 and 10:20-12 on Tuesday the 17th: a 20-minute calendar gap at 10:00.
        let busy = [BusyInterval(start: ny("09:00", day: 17), end: ny("10:00", day: 17)),
                    BusyInterval(start: ny("10:20", day: 17), end: ny("12:00", day: 17))]
        let window = ReminderWindow(id: UUID(), weekday: 2, startTime: "15:00:00", minutes: 25)   // Tuesdays 15:00
        let c = StudyRules.candidates(busy: busy, windows: [window], inputs: inputs(), settings: settings, now: ny("08:00", day: 17))
        XCTAssertTrue(c.contains(candidate(ny("10:00", day: 17), 20)))
        XCTAssertTrue(c.contains(OpportunityCandidate(start: ny("15:00", day: 17), minutes: 25, source: "window", windowId: window.id)))
        XCTAssertEqual(c, c.sorted { $0.start < $1.start })
        XCTAssertTrue(c.allSatisfy { $0.start > ny("08:00", day: 17) })
    }

    func testTheSameGapAlwaysGetsTheSameID() {
        let a = StudyRules.opportunityID(label: "P01", source: "calendar", start: ny("10:00", day: 17))
        XCTAssertEqual(a, StudyRules.opportunityID(label: "P01", source: "calendar", start: ny("10:00", day: 17)))
        XCTAssertNotEqual(a, StudyRules.opportunityID(label: "P02", source: "calendar", start: ny("10:00", day: 17)))
        XCTAssertNotEqual(a, StudyRules.opportunityID(label: "P01", source: "window", start: ny("10:00", day: 17)))
    }

    func testLoggingRemindersOnReminderDaysAndDayOne() {
        let e = enrollment()
        XCTAssertTrue(StudyRules.sendsLoggingReminder(e, at: ny("12:00", day: 16), timeZone: zone), "setup day")
        XCTAssertTrue(StudyRules.sendsLoggingReminder(e, at: ny("12:00", day: 17), timeZone: zone), "on day")
        XCTAssertFalse(StudyRules.sendsLoggingReminder(e, at: ny("12:00", day: 18), timeZone: zone), "off day")
        XCTAssertTrue(StudyRules.sendsLoggingReminder(e, at: ny("12:00", day: 23), timeZone: zone), "after the study: own settings")
        XCTAssertTrue(StudyRules.sendsLoggingReminder(nil, at: ny("12:00", day: 18), timeZone: zone), "not in the study")
    }

    @MainActor
    func testWatchOnlyReceivesScheduledStudyNudges() {
        let scheduledOn = StudyOpportunity(
            id: UUID(), start: ny("10:00", day: 17), minutes: 20, usableMin: 15,
            source: "calendar", windowId: nil, studyDay: 2, condition: .on,
            nudge: "scheduled", nudgeDetail: nil
        )
        let withheldOff = StudyOpportunity(
            id: UUID(), start: ny("11:00", day: 18), minutes: 20, usableMin: 15,
            source: "calendar", windowId: nil, studyDay: 3, condition: .off,
            nudge: "withheld", nudgeDetail: nil
        )
        let suppressed = StudyOpportunity(
            id: UUID(), start: ny("12:00", day: 19), minutes: 20, usableMin: 15,
            source: "calendar", windowId: nil, studyDay: 4, condition: .on,
            nudge: "suppressed", nudgeDetail: "no_permission"
        )

        let nudges = WatchPhoneBridge.studyNudges(
            [withheldOff, suppressed, scheduledOn],
            now: ny("09:00", day: 17)
        )

        XCTAssertEqual(nudges.map(\.windowId), [scheduledOn.id])
    }

    // MARK: Requests and missed nudges

    private func opportunity(_ start: Date, nudge: String = "scheduled") -> StudyOpportunity {
        StudyOpportunity(id: UUID(), start: start, minutes: 20, usableMin: 15, source: "calendar", windowId: nil,
                         studyDay: 2, condition: .on, nudge: nudge, nudgeDetail: nil)
    }

    func testARequestBelongsToTheGapFromTenMinutesBeforeUntilItEnds() {
        let o = opportunity(ny("10:00", day: 17))
        XCTAssertNil(StudyRules.containing(ny("09:49", day: 17), in: [o]))
        XCTAssertEqual(StudyRules.containing(ny("09:50", day: 17), in: [o])?.id, o.id)
        XCTAssertEqual(StudyRules.containing(ny("10:19", day: 17), in: [o])?.id, o.id)
        XCTAssertNil(StudyRules.containing(ny("10:20", day: 17), in: [o]))
    }

    func testMissedNudgeIsTheLatestUnansweredOneThatIsOver() {
        let early = opportunity(ny("09:00", day: 17))
        let late = opportunity(ny("13:00", day: 17))
        var tapped = opportunity(ny("15:00", day: 17)); tapped.opened = true
        let withheld = opportunity(ny("16:00", day: 17), nudge: "withheld")
        let ledger = [early, late, tapped, withheld]
        XCTAssertNil(StudyRules.missedNudge(in: ledger, now: ny("09:10", day: 17)), "still going")
        XCTAssertEqual(StudyRules.missedNudge(in: ledger, now: ny("18:00", day: 17))?.id, late.id)
        var answered = late; answered.asked = true
        XCTAssertEqual(StudyRules.missedNudge(in: [early, answered], now: ny("18:00", day: 17))?.id, early.id)
        XCTAssertNil(StudyRules.missedNudge(in: ledger, now: ny("14:00", day: 18)), "too long ago to ask")
    }

    // MARK: What is sent to the server

    func testEventsAlwaysSendEveryIdColumn() throws {
        let id = UUID()
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            ReminderEventInsert(opportunityId: id, kind: "dismissed"))) as! [String: Any]
        XCTAssertEqual(json["opportunity_id"] as? String, id.uuidString)
        XCTAssertTrue(json["outcome_id"] is NSNull)
        XCTAssertTrue(json["window_id"] is NSNull)
        XCTAssertTrue(json["detail"] is NSNull)
        // Still round-trips through the phone's queue.
        let back = try JSONDecoder().decode(ReminderEventInsert.self, from: JSONEncoder().encode(ReminderEventInsert(opportunityId: id, kind: "opened")))
        XCTAssertEqual(back.opportunityId, id)
    }

    func testGapAndOutcomeCarryTheStudyFields() throws {
        let id = UUID()
        let gap = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            GapInsert(startTime: Date(), minutes: 20, origin: .studyReminder, opportunityId: id))) as! [String: Any]
        XCTAssertEqual(gap["origin"] as? String, "study_reminder")
        XCTAssertEqual(gap["opportunity_id"] as? String, id.uuidString)

        let started = try JSONSerialization.jsonObject(with: JSONEncoder().encode(OutcomeUpdate(startedAt: Date()))) as! [String: Any]
        XCTAssertNotNil(started["started_at"])
        XCTAssertNil(started["completed"], "Start must not touch Done/Skip")

        let row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(opportunity(ny("10:00", day: 17)).insert)) as! [String: Any]
        XCTAssertEqual(Set(row.keys), ["id", "start_time", "minutes", "usable_min", "source", "window_id", "nudge", "nudge_detail"])
    }
}
