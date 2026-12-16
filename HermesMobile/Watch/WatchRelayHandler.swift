import Foundation

enum WatchRelayServerContext: Equatable, Sendable {
    case notSignedIn
    case unsupportedServer
    case ready(server: URL, serverKey: String, serverTitle: String, connection: BotConnection)

    var serverKey: String? {
        if case .ready(_, let key, _, _) = self { return key }
        return nil
    }
}

@MainActor final class WatchRelayHandler {
    typealias ContextProvider = @MainActor () -> WatchRelayServerContext
    typealias WireFactory = @MainActor (BotConnection, URL, String?) -> any BotTransport
    typealias AudioTranscriber = @MainActor (Data, String, String, BotConnection, URL) async throws -> TranscribeResponse
    typealias TurnExecutor = @MainActor (
        URL, BotConnection, ConversationTarget, String,
        @escaping @MainActor (WatchHermesTurnRunner.Update) -> Void
    ) async throws -> WatchHermesTurnRunner.Update

    private static let maxStoredTurns = 24
    private static let maxProfilesForRecentFetch = 4

    private struct TurnRecord {
        let serverKey: String
        var status: WatchTurnStatus
        var task: Task<Void, Never>?
    }

    private let contextProvider: ContextProvider
    private let makeWire: WireFactory
    private let transcribeAudio: AudioTranscriber
    private let executeTurn: TurnExecutor
    private let now: () -> Date

    var onSnapshotChanged: (@MainActor (WatchRelaySnapshot) -> Void)?
    var onTurnUpdated: (@MainActor (WatchTurnStatus) -> Void)?

    private var currentServerKey: String?
    private var currentServerState: WatchRelayServerState = .notSignedIn
    private var currentServerTitle: String?
    private var defaultProfile: String?
    private var cachedBots: [WatchBotSummary] = []
    private var cachedRecentChats: [WatchChatSummary] = []
    private var lastPublishedSnapshot: WatchRelaySnapshot?
    private var turns: [String: TurnRecord] = [:]
    private var turnOrder: [String] = []

    init(
        contextProvider: @escaping ContextProvider,
        makeWire: @escaping WireFactory = { BotClient(saved: $0, server: $1, profile: $2) },
        transcribeAudio: @escaping AudioTranscriber = { audio, mimeType, profile, connection, server in
            try await HermesTranscription.transcribe(audio: audio, mimeType: mimeType, profile: profile, saved: connection, server: server)
        },
        executeTurn: TurnExecutor? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.contextProvider = contextProvider
        self.makeWire = makeWire
        self.transcribeAudio = transcribeAudio
        self.executeTurn = executeTurn ?? { server, connection, target, promptText, onUpdate in
            let runner = WatchHermesTurnRunner(
                server: server, connection: connection, target: target,
                wire: makeWire(connection, server, target.profile),
                promptText: promptText, onUpdate: onUpdate
            )
            return try await runner.run()
        }
        self.now = now
    }

    var currentSnapshot: WatchRelaySnapshot {
        WatchRelaySnapshot.bounded(
            serverState: currentServerState, serverKey: currentServerKey, serverTitle: currentServerTitle,
            defaultProfile: defaultProfile, bots: cachedBots, recentChats: cachedRecentChats, updatedAt: now()
        )
    }

    @discardableResult
    func syncServerContext(_ context: WatchRelayServerContext? = nil) -> WatchRelaySnapshot {
        let resolved = context ?? contextProvider()
        switch resolved {
        case .notSignedIn:
            return resetIfNeeded(to: .notSignedIn)
        case .unsupportedServer:
            return resetIfNeeded(to: .unsupportedServer)
        case .ready(_, let serverKey, let serverTitle, _):
            if currentServerKey != serverKey || currentServerState != .ready {
                cancelAllTurns()
                currentServerState = .ready; currentServerKey = serverKey; currentServerTitle = serverTitle
                defaultProfile = nil; cachedBots = []; cachedRecentChats = []
                return publishSnapshot(force: true)
            }
            if currentServerTitle != serverTitle {
                currentServerTitle = serverTitle
                return publishSnapshot(force: true)
            }
            return lastPublishedSnapshot ?? publishSnapshot(force: false)
        }
    }

    func updateBots(_ profiles: [BotProfile], server: URL) {
        let context = contextProvider()
        _ = syncServerContext(context)
        guard case .ready(_, let activeKey, _, _) = context, activeKey == BotHistoryCache.Scope.key(server) else { return }
        let mapped = Self.mapBots(profiles)
        guard mapped != cachedBots else { return }
        cachedBots = mapped
        if defaultProfile == nil {
            defaultProfile = mapped.first(where: { $0.id == "default" })?.id ?? mapped.first?.id
        }
        _ = publishSnapshot(force: false)
    }

    func updateRecentChats(_ sessions: [SessionSummary], defaultProfile: String?, server: URL) {
        let context = contextProvider()
        _ = syncServerContext(context)
        guard case .ready(_, let activeKey, _, _) = context, activeKey == BotHistoryCache.Scope.key(server) else { return }
        let mapped = Self.mapSessionSummaries(sessions)
        guard mapped != cachedRecentChats || (defaultProfile != nil && defaultProfile != self.defaultProfile) else { return }
        cachedRecentChats = mapped
        if let defaultProfile, !defaultProfile.isEmpty { self.defaultProfile = defaultProfile }
        _ = publishSnapshot(force: false)
    }

    func handle(_ request: WatchRelayRequest) async -> WatchRelayResponse {
        switch request {
        case .refreshSnapshot: return await handleRefreshSnapshot()
        case .fetchMessages(let target, let limit): return await handleFetchMessages(target: target, limit: limit)
        case .sendVoiceNote(let metadata, let audioData): return handleVoiceNote(audioData: audioData, metadata: metadata)
        case .pollTurn(let requestID): return handlePollTurn(requestID: requestID)
        }
    }

    @discardableResult
    func handleVoiceNote(audioData: Data, metadata: WatchVoiceNoteMetadata) -> WatchRelayResponse {
        guard !audioData.isEmpty, audioData.count <= WatchRelayProtocol.maxVoiceFileBytes else {
            return .error(WatchRelayErrorPayload(code: .invalidRequest, message: String(localized: "The voice note recording was empty or too large.")))
        }
        let context = contextProvider()
        _ = syncServerContext(context)
        guard case .ready(let server, let serverKey, _, let connection) = context else {
            return .error(Self.unavailableError(for: context))
        }
        if let expected = metadata.expectedServerKey, !expected.isEmpty, expected != serverKey {
            return .error(WatchRelayErrorPayload(
                code: .serverChanged,
                message: String(localized: "The active Hermes server changed on iPhone. Refresh on Apple Watch and try again.")
            ))
        }
        if let existing = turns[metadata.requestID] { return .turn(existing.status) }

        let initial = WatchTurnStatus(
            requestID: metadata.requestID, phase: .transcribing,
            profile: metadata.target.profile, sessionKey: metadata.target.sessionKey, updatedAt: now()
        )
        storeTurn(initial, serverKey: serverKey, task: nil)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runVoiceNoteTurn(audioData: audioData, metadata: metadata, server: server, serverKey: serverKey, connection: connection)
        }
        turns[metadata.requestID]?.task = task
        onTurnUpdated?(initial)
        return .turn(initial)
    }

    func waitForTurn(requestID: String) async { await turns[requestID]?.task?.value }

    private func resetIfNeeded(to state: WatchRelayServerState) -> WatchRelaySnapshot {
        if currentServerState != state || currentServerKey != nil || !cachedBots.isEmpty || !cachedRecentChats.isEmpty {
            cancelAllTurns()
            currentServerState = state; currentServerKey = nil; currentServerTitle = nil
            defaultProfile = nil; cachedBots = []; cachedRecentChats = []
            return publishSnapshot(force: true)
        }
        return lastPublishedSnapshot ?? publishSnapshot(force: true)
    }

    private func handlePollTurn(requestID: String) -> WatchRelayResponse {
        let context = contextProvider()
        _ = syncServerContext(context)
        guard case .ready(_, let serverKey, _, _) = context else { return .error(Self.unavailableError(for: context)) }
        guard let record = turns[requestID], record.serverKey == serverKey else {
            return .error(WatchRelayErrorPayload(code: .turnNotFound, message: String(localized: "That voice request is no longer active on iPhone.")))
        }
        return .turn(record.status)
    }

    private func handleRefreshSnapshot() async -> WatchRelayResponse {
        let context = contextProvider()
        let base = syncServerContext(context)
        guard case .ready(let server, let serverKey, _, let connection) = context else { return .snapshot(base) }
        let wire = makeWire(connection, server, nil)
        defer { wire.close() }
        do {
            try await wire.connect()
            let roster = try await wire.call(.profilesList(includeSessions: true))
            var seen = Set<String>()
            let profiles = (roster["profiles"].list ?? []).compactMap(BotProfile.init).filter { seen.insert($0.id).inserted }
            let mappedBots = Self.mapBots(profiles)
            let activeProfile = (try? await wire.currentProfile())
                ?? profiles.first(where: { $0.id == "default" })?.id ?? profiles.first?.id ?? "default"
            var profilesToFetch = [activeProfile]
            for bot in mappedBots where !profilesToFetch.contains(bot.id) {
                profilesToFetch.append(bot.id)
                if profilesToFetch.count >= Self.maxProfilesForRecentFetch { break }
            }
            var rawChats: [WatchChatSummary] = []
            for profile in profilesToFetch {
                guard let page = try? await wire.sessionPage(profile: profile, offset: 0, archived: false) else { continue }
                for row in page.rows where row.archived != true && !row.isRoomSession {
                    rawChats.append(Self.mapSessionRow(row, fallbackProfile: profile))
                }
            }
            guard currentServerKey == serverKey else { return .snapshot(currentSnapshot) }
            defaultProfile = activeProfile
            cachedBots = mappedBots
            cachedRecentChats = Self.deduplicateAndSort(chats: rawChats)
            return .snapshot(publishSnapshot(force: true))
        } catch {
            return .error(Self.serverError(error, address: connection.address))
        }
    }

    private func handleFetchMessages(target: WatchChatTarget, limit: Int) async -> WatchRelayResponse {
        let context = contextProvider()
        _ = syncServerContext(context)
        guard case .ready(let server, _, _, let connection) = context else { return .error(Self.unavailableError(for: context)) }
        let boundedLimit = max(1, min(limit, WatchRelayProtocol.maxMessagesPerFetch))
        switch target {
        case .newChat(let profile):
            return .messages(WatchMessagesPayload(profile: profile, sessionKey: nil, title: nil, messages: [], isRunning: false))
        case .botChat(let profile):
            let wire = makeWire(connection, server, profile)
            defer { wire.close() }
            do {
                try await wire.connect()
                guard let rows = (try await wire.call(.sessionList(profile: profile)))["sessions"].list else {
                    return .error(WatchRelayErrorPayload(code: .serverError, message: BotFailure.unsupported.localizedDescription))
                }
                let botName = cachedBots.first(where: { $0.id == profile })?.name ?? profile
                guard let first = rows.first, let key = first["resolved_id"].text ?? first["id"].text, !key.isEmpty else {
                    return .messages(WatchMessagesPayload(profile: profile, sessionKey: nil, title: botName, messages: [], isRunning: false))
                }
                return try await fetchMessagesPayload(wire: wire, profile: profile, sessionKey: key, title: botName, limit: boundedLimit)
            } catch {
                return .error(Self.serverError(error, address: connection.address))
            }
        case .session(let profile, let sessionKey):
            let wire = makeWire(connection, server, profile)
            defer { wire.close() }
            do {
                try await wire.connect()
                let title = cachedRecentChats.first(where: { $0.profile == profile && $0.sessionKey == sessionKey })?.title
                return try await fetchMessagesPayload(wire: wire, profile: profile, sessionKey: sessionKey, title: title, limit: boundedLimit)
            } catch {
                return .error(Self.serverError(error, address: connection.address))
            }
        }
    }

    private func fetchMessagesPayload(wire: any BotTransport, profile: String, sessionKey: String,
                                      title: String?, limit: Int) async throws -> WatchRelayResponse {
        guard let rows = try await wire.sessionMessages(sessionKey, profile: profile, offset: 0) else {
            return .error(WatchRelayErrorPayload(code: .sessionNotFound, message: String(localized: "That conversation is no longer on Hermes.")))
        }
        let projected = HermesTranscriptProjection.project(rows, root: sessionKey)
        let mapped: [WatchMessageItem] = projected.messages.compactMap { message in
            let role: WatchMessageRole = message.role == "user" ? .user : message.role == "assistant" ? .assistant : .other
            guard role != .other,
                  let text = WatchRelayProtocol.truncated(message.content, limit: WatchRelayProtocol.maxMessageCharacters) else {
                return nil
            }
            let id = message.messageId ?? "\(sessionKey)-\(message.rowID ?? 0)-\(role.rawValue)"
            return WatchMessageItem(id: id, role: role, text: text, timestamp: message.timestamp.map(Date.init(timeIntervalSince1970:)))
        }
        let running = await isSessionRunning(wire: wire, profile: profile, sessionKey: sessionKey)
        return .messages(WatchMessagesPayload(profile: profile, sessionKey: sessionKey, title: title, messages: Array(mapped.suffix(limit)), isRunning: running))
    }

    private func isSessionRunning(wire: any BotTransport, profile: String, sessionKey: String) async -> Bool {
        guard let items = (try? await wire.call(.sessionActiveList(profile: profile)))?["sessions"].list else { return false }
        return items.contains { $0["session_key"].text == sessionKey && BotLiveStatus(wire: $0["status"].text) != nil }
    }

    private func runVoiceNoteTurn(audioData: Data, metadata: WatchVoiceNoteMetadata, server: URL,
                                  serverKey: String, connection: BotConnection) async {
        let profile = metadata.target.profile
        let requestID = metadata.requestID
        do {
            let transcription = try await transcribeAudio(audioData, metadata.mimeType, profile, connection, server)
            guard currentServerKey == serverKey, !Task.isCancelled else { return }
            if let error = transcription.error, !error.isEmpty {
                updateTurn(requestID: requestID) {
                    $0.phase = .failed
                    $0.error = WatchRelayErrorPayload(code: .transcriptionFailed, message: error)
                }
                return
            }
            let transcript = (transcription.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                updateTurn(requestID: requestID) {
                    $0.phase = .failed
                    $0.error = WatchRelayErrorPayload(code: .emptyTranscript, message: String(localized: "No speech was heard. Hold the button and speak clearly."))
                }
                return
            }
            updateTurn(requestID: requestID) { $0.phase = .sending; $0.transcript = transcript }
            let target = try await resolveConversationTarget(metadata.target, server: server, connection: connection)
            guard currentServerKey == serverKey, !Task.isCancelled else { return }
            let finalUpdate = try await executeTurn(server, connection, target, transcript) { [weak self] update in
                guard let self, self.currentServerKey == serverKey else { return }
                self.apply(update, to: requestID)
            }
            guard currentServerKey == serverKey, !Task.isCancelled else { return }
            apply(finalUpdate, to: requestID)
            if finalUpdate.phase == .completed { _ = await handleRefreshSnapshot() }
        } catch is CancellationError {
            return
        } catch {
            guard currentServerKey == serverKey else { return }
            let payload = Self.serverError(error, address: connection.address)
            updateTurn(requestID: requestID) { $0.phase = .failed; $0.error = payload }
        }
    }

    private func apply(_ update: WatchHermesTurnRunner.Update, to requestID: String) {
        updateTurn(requestID: requestID) { status in
            status.phase = update.phase
            if let key = update.sessionKey { status.sessionKey = key }
            if let title = update.chatTitle { status.chatTitle = title }
            if let reply = update.replyText { status.replyText = reply }
            if let errorMessage = update.errorMessage {
                status.error = WatchRelayErrorPayload(code: .serverError, message: errorMessage)
            }
        }
    }

    private func resolveConversationTarget(_ target: WatchChatTarget, server: URL, connection: BotConnection) async throws -> ConversationTarget {
        switch target {
        case .newChat(let profile): return .new(profile: profile)
        case .session(let profile, let key): return .session(profile: profile, key: key)
        case .botChat(let profile):
            let wire = makeWire(connection, server, profile)
            defer { wire.close() }
            try await wire.connect()
            if let rows = (try await wire.call(.sessionList(profile: profile)))["sessions"].list, !rows.isEmpty {
                return .canonicalChat(profile: profile)
            }
            await wire.keepPlatformNote(profile: profile)
            let created = try await wire.call(.sessionCreate(profile: profile))
            guard let runtime = created["session_id"].text, !runtime.isEmpty else { throw BotFailure.unsupported }
            if !wire.speaksCanonicalProtocol {
                do { _ = try await wire.call(.sessionTitle(sessionID: runtime)) } catch BotFailure.rejected(4022) {}
            }
            return .canonicalChat(profile: profile)
        }
    }

    private func storeTurn(_ status: WatchTurnStatus, serverKey: String, task: Task<Void, Never>?) {
        turns[status.requestID] = TurnRecord(serverKey: serverKey, status: status, task: task)
        turnOrder.removeAll { $0 == status.requestID }
        turnOrder.append(status.requestID)
        while turnOrder.count > Self.maxStoredTurns {
            let oldest = turnOrder.removeFirst()
            turns[oldest]?.task?.cancel()
            turns.removeValue(forKey: oldest)
        }
    }

    private func updateTurn(requestID: String, _ mutate: (inout WatchTurnStatus) -> Void) {
        guard var record = turns[requestID] else { return }
        mutate(&record.status)
        record.status.updatedAt = now()
        turns[requestID] = record
        onTurnUpdated?(record.status)
    }

    private func cancelAllTurns() {
        turns.values.forEach { $0.task?.cancel() }
        turns.removeAll()
        turnOrder.removeAll()
    }

    @discardableResult
    private func publishSnapshot(force: Bool) -> WatchRelaySnapshot {
        let snapshot = currentSnapshot
        if !force, let previous = lastPublishedSnapshot, Self.sameContent(previous, snapshot) { return previous }
        lastPublishedSnapshot = snapshot
        onSnapshotChanged?(snapshot)
        return snapshot
    }

    private static func sameContent(_ lhs: WatchRelaySnapshot, _ rhs: WatchRelaySnapshot) -> Bool {
        lhs.version == rhs.version && lhs.serverState == rhs.serverState && lhs.serverKey == rhs.serverKey
            && lhs.serverTitle == rhs.serverTitle && lhs.defaultProfile == rhs.defaultProfile
            && lhs.bots == rhs.bots && lhs.recentChats == rhs.recentChats
    }

    private static func mapBots(_ profiles: [BotProfile]) -> [WatchBotSummary] {
        profiles.filter { !$0.hidden }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            switch (lhs.lastActive, rhs.lastActive) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        .prefix(WatchRelayProtocol.maxBots)
        .map {
            WatchBotSummary(id: $0.id, name: $0.name, subtitle: $0.preview ?? $0.description,
                            lastActiveAt: $0.lastActive, canonicalSessionKey: $0.canonicalTipID ?? $0.canonicalID, pinned: $0.pinned)
        }
    }

    private static func mapSessionSummaries(_ summaries: [SessionSummary]) -> [WatchChatSummary] {
        let raw: [WatchChatSummary] = summaries.compactMap { summary in
            guard summary.archived != true, summary.sessionSource != "cron", let key = summary.sessionId, !key.isEmpty else { return nil }
            let profile = summary.profile.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
            let title = summary.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let timestamp = (summary.lastMessageAt ?? summary.createdAt).map(Date.init(timeIntervalSince1970:))
            return WatchChatSummary(
                sessionKey: key, profile: profile,
                title: title.isEmpty ? String(localized: "Untitled Session") : title,
                preview: summary.hermes?.preview, lastActiveAt: timestamp, isBotChat: summary.hermes?.isBotChat == true
            )
        }
        return deduplicateAndSort(chats: raw)
    }

    private static func mapSessionRow(_ row: HermesSessionRow, fallbackProfile: String) -> WatchChatSummary {
        let profile = row.profile.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackProfile
        let title: String
        if row.isBotChat {
            title = String(localized: "Bot Chat · \(profile)")
        } else {
            let cleaned = MessageAttachment.hermesTitle(row.title)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            title = cleaned.isEmpty ? String(localized: "Untitled Session") : cleaned
        }
        return WatchChatSummary(
            sessionKey: row.id, profile: profile, title: title,
            preview: MessageAttachment.hermesTitle(row.preview),
            lastActiveAt: (row.lastActive ?? row.startedAt).map(Date.init(timeIntervalSince1970:)),
            isBotChat: row.isBotChat
        )
    }

    private static func deduplicateAndSort(chats: [WatchChatSummary]) -> [WatchChatSummary] {
        var seen = Set<String>()
        return chats.sorted { lhs, rhs in
            switch (lhs.lastActiveAt, rhs.lastActiveAt) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.id < rhs.id
            }
        }
        .filter { seen.insert($0.id).inserted }
        .prefix(WatchRelayProtocol.maxRecentChats)
        .map { $0 }
    }

    private static func unavailableError(for context: WatchRelayServerContext) -> WatchRelayErrorPayload {
        switch context {
        case .notSignedIn:
            return WatchRelayErrorPayload(code: .notSignedIn, message: String(localized: "Sign in to a Hermes server in Hermex on iPhone."))
        case .unsupportedServer:
            return WatchRelayErrorPayload(code: .unsupportedServer, message: String(localized: "Switch to a Hermes server in Hermex on iPhone."))
        case .ready:
            return WatchRelayErrorPayload(code: .unknown, message: String(localized: "Unable to reach Hermes."))
        }
    }

    private static func serverError(_ error: Error, address: URL) -> WatchRelayErrorPayload {
        if let runnerError = error as? WatchTurnRunnerError {
            return WatchRelayErrorPayload(code: .serverError, message: runnerError.localizedDescription)
        }
        if case BotFailure.rejected(401) = error {
            return WatchRelayErrorPayload(code: .notSignedIn, message: String(localized: "Your Hermes sign-in expired. Open Hermex on iPhone to sign in again."))
        }
        if case BotFailure.signInExpired = error {
            return WatchRelayErrorPayload(code: .notSignedIn, message: String(localized: "Your Hermes sign-in expired. Open Hermex on iPhone to sign in again."))
        }
        return WatchRelayErrorPayload(code: .serverError, message: BotConnectionAdvice.message(for: error, address: address))
    }
}
