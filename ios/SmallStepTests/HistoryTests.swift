import XCTest
@testable import SmallStep

final class HistoryTests: XCTestCase {
    private let card = SuggestionCard(id: UUID(), title: "Stretch", description: "d", durationMin: 10, position: 0)

    private func row(chosen: Bool, completed: Bool?) -> HistoryOutcome {
        let json = """
        {"id":"\(UUID().uuidString)","chosen_suggestion_id":\(chosen ? "\"\(card.id.uuidString)\"" : "null"),
         "completed":\(completed.map { $0 ? "true" : "false" } ?? "null"),"skip_reason":null,"fit_rating":null,
         "none_reason":\(chosen ? "null" : "\"not_now\""),"ts":"2026-11-17T15:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try! decoder.decode(HistoryOutcome.self, from: Data(json.utf8))
    }

    func testOnlyChosenUnloggedActivitiesCanBeOpenedFromHistory() {
        let open = HistoryEntry(row: row(chosen: true, completed: nil), card: card)
        XCTAssertTrue(open.isOpen)
        XCTAssertEqual(open.openCard, card)
        XCTAssertEqual(open.status, "Still open")
        XCTAssertEqual(open.title, "Stretch")

        XCTAssertFalse(HistoryEntry(row: row(chosen: true, completed: true), card: card).isOpen, "already Done")
        XCTAssertFalse(HistoryEntry(row: row(chosen: true, completed: false), card: card).isOpen, "already Skipped")
        XCTAssertFalse(HistoryEntry(row: row(chosen: false, completed: nil), card: nil).isOpen, "None of these")
    }
}
