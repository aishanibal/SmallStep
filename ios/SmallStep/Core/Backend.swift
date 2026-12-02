import Foundation
import Supabase

/// Errors with wording that is safe to show to a participant.
enum BackendError: LocalizedError {
    case notConfigured
    case signUpNeedsConfirmation
    case emailAlreadyUsed
    case sessionNotKept
    case setupIncomplete
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: "The app isn't connected yet."
        case .signUpNeedsConfirmation: "Check your email to confirm your account, then sign in."
        case .emailAlreadyUsed: "An account with that email already exists. Try signing in instead."
        case .sessionNotKept: "This phone couldn't keep you signed in. Please try again."
        case .setupIncomplete: "Let's finish setting up first."
        case .server(let detail): detail
        }
    }
}

enum SignInResult { case signedIn, unknownCredentials }

/// All network calls in one place. Everything runs as the signed-in participant under Row Level Security.
final class Backend {
    let client: SupabaseClient

    init?() {
        guard let url = AppConfig.supabaseURL, let key = AppConfig.publishableKey else { return nil }
        client = SupabaseClient(
            supabaseURL: url, supabaseKey: key,
            options: SupabaseClientOptions(auth: .init(emitLocalSessionAsInitialSession: true))
        )
    }

    // MARK: Auth

    func currentUserID() async -> UUID? {
        try? await requireUserID()
    }

    /// The signed-in participant, or an error the login screen can show. A missing keychain session
    /// must not look like a successful sign-in.
    func requireUserID() async throws -> UUID {
        do {
            let session = try await client.auth.session
            if session.isExpired { throw BackendError.sessionNotKept }
            return session.user.id
        } catch let error as BackendError {
            throw error
        } catch {
            throw BackendError.sessionNotKept
        }
    }

    func signIn(email: String, password: String) async throws -> SignInResult {
        do {
            _ = try await client.auth.signIn(email: email, password: password)
            return .signedIn
        } catch let error as AuthError {
            if case .api(_, let code, _, _) = error, code == .invalidCredentials { return .unknownCredentials }
            throw error
        }
    }

    func createAccount(email: String, password: String) async throws {
        let response: AuthResponse
        do {
            response = try await client.auth.signUp(email: email, password: password)
        } catch let error as AuthError {
            if case .api(_, let code, _, _) = error, code == .emailExists || code == .userAlreadyExists {
                throw BackendError.emailAlreadyUsed
            }
            throw error
        }
        // GoTrue hides an existing account as a user with no identities and no session.
        if response.session == nil {
            if response.user.identities?.isEmpty == true { throw BackendError.emailAlreadyUsed }
            throw BackendError.signUpNeedsConfirmation
        }
    }

    func signOut() async { try? await client.auth.signOut() }

    // MARK: Profile and activities

    func loadProfile(_ id: UUID) async throws -> ProfileRow {
        try await client.from("profiles").select().eq("id", value: id).single().execute().value
    }

    func updateProfile(_ id: UUID, _ update: ProfileUpdate) async throws {
        try await client.from("profiles").update(update).eq("id", value: id).execute()
    }

    func loadActivities(_ id: UUID) async throws -> [ActivityRow] {
        try await client.from("activities").select().eq("participant_id", value: id)
            .order("created_at").execute().value
    }

    /// Makes the stored list match `drafts`: update the ones with ids, insert new ones, delete the rest.
    func saveActivities(existing: [ActivityRow], drafts: [ActivityDraft]) async throws {
        let keep = Set(drafts.compactMap(\.savedID))
        for gone in existing where !keep.contains(gone.id) {
            try await client.from("activities").delete().eq("id", value: gone.id).execute()
        }
        for draft in drafts {
            if let id = draft.savedID {
                try await client.from("activities").update(draft.write).eq("id", value: id).execute()
            } else {
                try await client.from("activities").insert(draft.write).execute()
            }
        }
    }

    // MARK: Gaps and suggestions

    func insertGap(_ gap: GapInsert) async throws -> UUID {
        let row: IDRow = try await client.from("gaps").insert(gap).select("id").single().execute().value
        return row.id
    }

    func suggest(gapID: UUID) async throws -> SuggestionSet {
        do {
            return try await client.functions.invoke("suggest", options: FunctionInvokeOptions(body: ["gap_id": gapID.uuidString]))
        } catch FunctionsError.httpError(let code, let data) {
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            if reason == "setup_incomplete" { throw BackendError.setupIncomplete }
            throw BackendError.server("Something went wrong on our side (\(code)). Please try again in a moment.")
        }
    }

    /// Developer screen only.
    func devInfo() async throws -> DevInfo {
        do {
            return try await client.functions.invoke("dev-info", options: FunctionInvokeOptions(body: [String: String]()))
        } catch FunctionsError.httpError(let code, _) {
            throw BackendError.server("dev-info returned \(code).")
        }
    }

    // MARK: Outcomes

    func chooseSuggestion(setID: UUID, suggestionID: UUID) async throws -> UUID {
        let row: IDRow = try await client.from("outcomes")
            .insert(OutcomeInsert(setId: setID, chosenSuggestionId: suggestionID)).select("id").single().execute().value
        return row.id
    }

    func chooseNone(setID: UUID, reason: String) async throws {
        try await client.from("outcomes").insert(OutcomeInsert(setId: setID, noneReason: reason)).execute()
    }

    /// Marks a set as "asked for other ideas." A second tap on the same set is already saved.
    func recordAnother(setID: UUID) async throws {
        do {
            try await chooseNone(setID: setID, reason: "wanted_another")
        } catch {
            let code = (error as? PostgrestError)?.code
            let message = error.localizedDescription.lowercased()
            guard code == "23505" || message.contains("duplicate") || message.contains("unique") else { throw error }
        }
    }

    func updateOutcome(_ id: UUID, _ update: OutcomeUpdate) async throws {
        try await client.from("outcomes").update(update).eq("id", value: id).execute()
    }

    /// True while a chosen outcome still needs Done or Skip. Used before opening the screen from a reminder.
    func outcomeIsOpen(_ id: UUID) async throws -> Bool {
        let rows: [OutcomeRow] = try await client.from("outcomes")
            .select("id, set_id, chosen_suggestion_id, completed").eq("id", value: id).execute().value
        return rows.first.map { $0.chosenSuggestionId != nil && $0.completed == nil } ?? false
    }

    /// Completed outcomes per activity for the week starting at `weekStart`. Totals only; sources stay hidden.
    func weeklyProgress(weekStart: Date) async throws -> [ProgressRow] {
        struct Params: Encodable { let week_start: Date }
        return try await client.rpc("weekly_progress", params: Params(week_start: weekStart)).execute().value
    }

    // MARK: Reminders

    /// The student's current free-time windows (removed ones are kept on the server but not returned).
    func loadWindows(_ participant: UUID) async throws -> [ReminderWindow] {
        try await client.from("reminder_windows").select("id, weekday, start_time, minutes")
            .eq("participant_id", value: participant).is("removed_at", value: nil)
            .order("weekday").order("start_time").execute().value
    }

    func insertWindows(_ windows: [ReminderWindowInsert]) async throws {
        guard !windows.isEmpty else { return }
        try await client.from("reminder_windows").insert(windows).execute()
    }

    func removeWindow(_ id: UUID) async throws {
        struct Removed: Encodable { let removed_at: Date }
        try await client.from("reminder_windows").update(Removed(removed_at: Date())).eq("id", value: id).execute()
    }

    func updateReminderSettings(_ id: UUID, _ update: ReminderSettingsUpdate) async throws {
        try await client.from("profiles").update(update).eq("id", value: id).execute()
    }

    /// Sends queued reminder events and returns the ids that no longer need sending: saved, or refused by
    /// the server (for example an outcome that no longer exists). Network failures stay queued. Resends are ignored.
    func uploadReminderEvents(_ events: [ReminderEventInsert]) async -> Set<UUID> {
        func send(_ batch: [ReminderEventInsert]) async throws {
            try await client.from("reminder_events")
                .upsert(batch, onConflict: "id", returning: .minimal, ignoreDuplicates: true).execute()
        }
        guard !events.isEmpty else { return [] }
        if (try? await send(events)) != nil { return Set(events.map(\.id)) }
        var finished: Set<UUID> = []
        for event in events {
            do { try await send([event]); finished.insert(event.id) }
            catch is PostgrestError { finished.insert(event.id) }
            catch { break }
        }
        return finished
    }

    // MARK: Study

    /// The participant's study enrollment, or nil when they aren't in the study.
    func loadEnrollment(_ participant: UUID) async throws -> StudyEnrollment? {
        let rows: [StudyEnrollment] = try await client.from("study_enrollments")
            .select("label, start_date, day_plan, ended_at").eq("participant_id", value: participant).execute().value
        return rows.first
    }

    /// Sends eligible gaps that have started and returns the ids that no longer need sending (same rules as
    /// `uploadReminderEvents`). A gap already on the server is ignored.
    func uploadOpportunities(_ rows: [StudyOpportunityInsert]) async -> Set<UUID> {
        func send(_ batch: [StudyOpportunityInsert]) async throws {
            try await client.from("study_opportunities")
                .upsert(batch, onConflict: "id", returning: .minimal, ignoreDuplicates: true).execute()
        }
        guard !rows.isEmpty else { return [] }
        if (try? await send(rows)) != nil { return Set(rows.map(\.id)) }
        var finished: Set<UUID> = []
        for row in rows {
            do { try await send([row]); finished.insert(row.id) }
            catch is PostgrestError { finished.insert(row.id) }
            catch { break }
        }
        return finished
    }

    /// Developer screen: takes this account out of the study (recorded as ended by the app).
    func leaveStudy() async throws {
        try await client.rpc("study_leave").execute()
    }

    /// How many chosen activities still need Done or Skip. Counts only; nothing else is read.
    func openOutcomeCount(_ participant: UUID) async throws -> Int {
        let response = try await client.from("outcomes")
            .select("id", head: true, count: .exact)
            .eq("participant_id", value: participant)
            .not("chosen_suggestion_id", operator: .is, value: "null")
            .is("completed", value: nil)
            .execute()
        return response.count ?? 0
    }

    /// The most recent chosen-but-unresolved outcome, if any.
    func pendingOutcome(_ participant: UUID) async throws -> PendingOutcome? {
        let rows: [OutcomeRow] = try await client.from("outcomes")
            .select("id, set_id, chosen_suggestion_id, completed")
            .eq("participant_id", value: participant).order("ts", ascending: false).limit(5).execute().value
        guard let open = rows.first(where: { $0.chosenSuggestionId != nil && $0.completed == nil }),
              let suggestionID = open.chosenSuggestionId else { return nil }
        let card: SuggestionCard = try await client.from("suggestions")
            .select("id, title, description, duration_min, position").eq("id", value: suggestionID).single().execute().value
        return PendingOutcome(outcomeId: open.id, card: card)
    }

    /// Newest first. Titles come from the cards the participant is allowed to read. Sources stay hidden.
    func loadHistory(_ participant: UUID) async throws -> [HistoryEntry] {
        let rows: [HistoryOutcome] = try await client.from("outcomes")
            .select("id, chosen_suggestion_id, completed, skip_reason, fit_rating, none_reason, ts")
            .eq("participant_id", value: participant).order("ts", ascending: false).limit(100).execute().value
        let chosen = Array(Set(rows.compactMap(\.chosenSuggestionId)))
        var cards: [UUID: SuggestionCard] = [:]
        if !chosen.isEmpty {
            let fetched: [SuggestionCard] = try await client.from("suggestions")
                .select("id, title, description, duration_min, position").in("id", values: chosen).execute().value
            for card in fetched { cards[card.id] = card }
        }
        return rows.map { HistoryEntry(row: $0, card: $0.chosenSuggestionId.flatMap { cards[$0] }) }
    }
}
