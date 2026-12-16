import XCTest
@testable import HermesMobile

@MainActor final class WatchRelayTests: XCTestCase {
    private let serverA = URL(string: "https://hermes-a.example")!
    private let serverB = URL(string: "https://hermes-b.example")!
    private lazy var connectionA = BotConnection(
        id: UUID(), name: "Alpha", address: serverA, username: "user", password: "secret"
    )

    override func tearDown() {
        HermesHostFixture.reset()
        super.tearDown()
    }

    func testSnapshotBoundingTrimsOversizedPayloadsUnderContextLimit() throws {
        let bots = (0..<40).map { index in
            WatchBotSummary(
                id: "bot-\(index)",
                name: "Bot \(index)",
                subtitle: String(repeating: "a", count: 300),
                lastActiveAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                canonicalSessionKey: "canon-\(index)",
                pinned: index == 0
            )
        }
        let chats = (0..<40).map { index in
            WatchChatSummary(
                sessionKey: "sess-\(index)",
                profile: "default",
                title: String(repeating: "Title ", count: 30),
                preview: String(repeating: "Preview ", count: 40),
                lastActiveAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            )
        }

        let bounded = WatchRelaySnapshot.bounded(
            serverState: .ready,
            serverKey: "digest-a",
            serverTitle: "Home Hermes",
            defaultProfile: "default",
            bots: bots,
            recentChats: chats,
            updatedAt: Date(timeIntervalSince1970: 1_700_001_000),
            maxBytes: 2_048
        )

        let encoded = try WatchRelayCodec.encode(bounded)
        XCTAssertLessThanOrEqual(encoded.count, 2_048)
        XCTAssertEqual(bounded.serverState, .ready)
        XCTAssertEqual(bounded.serverKey, "digest-a")
        XCTAssertLessThanOrEqual(bounded.bots.count, WatchRelayProtocol.maxBots)
        XCTAssertLessThanOrEqual(bounded.recentChats.count, WatchRelayProtocol.maxRecentChats)
        if let firstSubtitle = bounded.bots.first?.subtitle {
            XCTAssertLessThanOrEqual(firstSubtitle.count, WatchRelayProtocol.maxPreviewCharacters)
        }
    }

    func testRelayRequestAndResponseDictionaryRoundTripAndTolerantDecoding() throws {
        let metadata = WatchVoiceNoteMetadata(
            requestID: "req-1",
            target: .session(profile: "research", sessionKey: "s-42"),
            mimeType: "audio/m4a",
            durationSeconds: 4.5,
            expectedServerKey: "digest-a"
        )
        let request = WatchRelayRequest.sendVoiceNote(metadata: metadata, audioData: Data("aac-bytes".utf8))
        let reqDict = try WatchRelayCodec.encodeDictionary(request, key: WatchRelayProtocol.requestPayloadKey)
        let decodedRequest = try WatchRelayCodec.decodeDictionary(
            WatchRelayRequest.self,
            from: reqDict,
            key: WatchRelayProtocol.requestPayloadKey
        )
        XCTAssertEqual(decodedRequest, request)

        let turn = WatchTurnStatus(
            requestID: "req-1",
            phase: .completed,
            profile: "research",
            sessionKey: "s-42",
            chatTitle: "Notes",
            transcript: "Check my calendar",
            replyText: "You have one meeting at 3 PM.",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_123)
        )
        let response = WatchRelayResponse.turn(turn)
        let respDict = try WatchRelayCodec.encodeDictionary(response, key: WatchRelayProtocol.responsePayloadKey)
        let decodedResponse = try WatchRelayCodec.decodeDictionary(
            WatchRelayResponse.self,
            from: respDict,
            key: WatchRelayProtocol.responsePayloadKey
        )
        XCTAssertEqual(decodedResponse, response)

        let forwardCompatJSON = Data("""
        {
          "version": 2,
          "serverState": "future_state",
          "bots": [{"id": "default", "extraField": true}],
          "recentChats": [{"sessionKey": "s1", "profile": "default", "unknownFlag": 99}],
          "unexpectedRoot": "ignored"
        }
        """.utf8)
        let decodedSnapshot = try WatchRelayCodec.decode(WatchRelaySnapshot.self, from: forwardCompatJSON)
        XCTAssertEqual(decodedSnapshot.serverState, .unknown)
        XCTAssertEqual(decodedSnapshot.bots.first?.id, "default")
        XCTAssertEqual(decodedSnapshot.bots.first?.name, "default")
        XCTAssertEqual(decodedSnapshot.recentChats.first?.sessionKey, "s1")
    }

    func testServerStateChangesClearSnapshotAndBlockLegacyOrSignedOutRequests() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        var currentContext: WatchRelayServerContext = .ready(
            server: serverA,
            serverKey: keyA,
            serverTitle: "Home",
            connection: connectionA
        )
        var published: [WatchRelaySnapshot] = []
        let handler = WatchRelayHandler(contextProvider: { currentContext })
        handler.onSnapshotChanged = { published.append($0) }

        handler.updateBots([BotProfile(.object(["name": .string("default"), "display_name": .string("Hermes")]))!], server: serverA)
        XCTAssertEqual(published.last?.bots.count, 1)

        currentContext = .unsupportedServer
        let unsupported = await handler.handle(.refreshSnapshot)
        guard case .snapshot(let unsupportedSnapshot) = unsupported else {
            return XCTFail("Expected snapshot response")
        }
        XCTAssertEqual(unsupportedSnapshot.serverState, .unsupportedServer)
        XCTAssertTrue(unsupportedSnapshot.bots.isEmpty)
        XCTAssertTrue(unsupportedSnapshot.recentChats.isEmpty)

        let voiceOnWebui = handler.handleVoiceNote(
            audioData: Data("audio".utf8),
            metadata: WatchVoiceNoteMetadata(requestID: "req-webui", target: .newChat(profile: "default"), durationSeconds: 2)
        )
        guard case .error(let webuiError) = voiceOnWebui else { return XCTFail("Expected error") }
        XCTAssertEqual(webuiError.code, .unsupportedServer)

        currentContext = .notSignedIn
        let fetchWhileSignedOut = await handler.handle(.fetchMessages(target: .botChat(profile: "default"), limit: 10))
        guard case .error(let signedOutError) = fetchWhileSignedOut else { return XCTFail("Expected error") }
        XCTAssertEqual(signedOutError.code, .notSignedIn)
    }

    func testMultiServerIsolationDropsOtherServersAndRejectsMismatchedVoiceNotes() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let keyB = BotHistoryCache.Scope.key(serverB)
        let handler = WatchRelayHandler(contextProvider: {
            .ready(server: self.serverA, serverKey: keyA, serverTitle: "Alpha", connection: self.connectionA)
        })

        handler.updateBots([BotProfile(.object(["name": .string("beta-bot")]))!], server: serverB)
        XCTAssertTrue(handler.currentSnapshot.bots.isEmpty)

        let mismatched = handler.handleVoiceNote(
            audioData: Data("audio".utf8),
            metadata: WatchVoiceNoteMetadata(
                requestID: "req-mismatch",
                target: .newChat(profile: "default"),
                durationSeconds: 3,
                expectedServerKey: keyB
            )
        )
        guard case .error(let error) = mismatched else { return XCTFail("Expected serverChanged error") }
        XCTAssertEqual(error.code, .serverChanged)
    }

    func testRefreshSnapshotFetchesBotsAndRecentChatsWithoutLeakingServerAddress() async throws {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let wire = WatchRelayMockWire()
        wire.profilesReply = .object([
            "profiles": .array([
                .object(["name": .string("default"), "display_name": .string("Hermes"), "ui_meta": .object(["hermes-bots": .object(["pinned": .bool(true)])])]),
                .object(["name": .string("hidden-bot"), "ui_meta": .object(["hermes-bots": .object(["hidden": .bool(true)])])])
            ])
        ])
        wire.activeProfile = "default"
        wire.pages["default"] = HermesSessionPage(rows: [
            HermesSessionRow(id: "sess-1", title: "Morning Plan", preview: "Three items", lastActive: 1_700_000_500, profile: "default"),
            HermesSessionRow(id: "room-1", title: "Group: Team", hidden: true, profile: "default")
        ])

        let handler = WatchRelayHandler(
            contextProvider: { .ready(server: self.serverA, serverKey: keyA, serverTitle: "Home", connection: self.connectionA) },
            makeWire: { _, _, _ in wire }
        )

        let response = await handler.handle(.refreshSnapshot)
        guard case .snapshot(let snapshot) = response else { return XCTFail("Expected snapshot") }
        XCTAssertEqual(snapshot.serverState, .ready)
        XCTAssertEqual(snapshot.serverKey, keyA)
        XCTAssertEqual(snapshot.serverTitle, "Home")
        XCTAssertEqual(snapshot.bots.map(\.id), ["default"])
        XCTAssertEqual(snapshot.recentChats.map(\.sessionKey), ["sess-1"])

        let serialized = String(decoding: try WatchRelayCodec.encode(snapshot), as: UTF8.self)
        XCTAssertFalse(serialized.contains("hermes-a.example"))
        XCTAssertFalse(serialized.contains("secret"))
    }

    func testFetchMessagesResolvesBotChatAndProjectsLatestUserAndAssistantReplies() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let wire = WatchRelayMockWire()
        wire.botChatRows["default"] = [
            .object(["id": .string("root-1"), "resolved_id": .string("tip-1")])
        ]
        wire.messages["tip-1"] = [
            .object(["id": .number(1), "role": .string("user"), "content": .string("What is on my list?"), "timestamp": .number(100)]),
            .object(["id": .number(2), "role": .string("tool"), "tool_call_id": .string("call-1"), "content": .string("hidden tool output")]),
            .object(["id": .number(3), "role": .string("assistant"), "content": .string("Buy milk and walk the dog."), "timestamp": .number(102)]),
            .object(["id": .number(4), "role": .string("user"), "content": .string("Thanks"), "timestamp": .number(105)]),
            .object(["id": .number(5), "role": .string("assistant"), "content": .string("Anytime."), "timestamp": .number(106)])
        ]
        wire.activeSessions = [
            .object(["session_key": .string("tip-1"), "status": .string("working")])
        ]

        let handler = WatchRelayHandler(
            contextProvider: { .ready(server: self.serverA, serverKey: keyA, serverTitle: "Home", connection: self.connectionA) },
            makeWire: { _, _, _ in wire }
        )

        let response = await handler.handle(.fetchMessages(target: .botChat(profile: "default"), limit: 2))
        guard case .messages(let payload) = response else { return XCTFail("Expected messages") }
        XCTAssertEqual(payload.sessionKey, "tip-1")
        XCTAssertTrue(payload.isRunning)
        XCTAssertEqual(payload.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(payload.messages.map(\.text), ["Thanks", "Anytime."])
    }

    func testVoiceNoteTranscribesViaHermesEndpointAndStreamsReplyToCompletion() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let connections = HermesConnections(configuration: {
            HermesHostFixture.configuration { request in
                request.url?.path == "/api/audio/transcribe"
                    ? .json(200, .object(["ok": .bool(true), "transcript": .string("Summarize my day"), "provider": .string("local")]))
                    : nil
            }
        })
        let wire = WatchRelayMockWire()
        wire.onPromptSubmit = { [weak wire] runtime, _ in
            Task { @MainActor in
                wire?.emit(seq: 1, sessionID: runtime, type: "message.start", payload: .object(["turn_id": .string("t1")]))
                wire?.emit(seq: 2, sessionID: runtime, type: "message.delta", payload: .object(["text": .string("You have ")]))
                wire?.emit(seq: 3, sessionID: runtime, type: "message.delta", payload: .object(["text": .string("two meetings today.")]))
                wire?.emit(seq: 4, sessionID: runtime, type: "message.complete", payload: .object(["status": .string("ok")]))
                wire?.emit(seq: 5, sessionID: runtime, type: "session.info", payload: .object(["running": .bool(false)]))
            }
        }

        var observedPhases: [WatchTurnPhase] = []
        let handler = WatchRelayHandler(
            contextProvider: { .ready(server: self.serverA, serverKey: keyA, serverTitle: "Home", connection: self.connectionA) },
            makeWire: { _, _, _ in wire },
            transcribeAudio: { audio, mimeType, profile, connection, server in
                try await HermesTranscription.transcribe(
                    audio: audio, mimeType: mimeType, profile: profile,
                    saved: connection, server: server, connections: connections
                )
            }
        )
        handler.onTurnUpdated = { observedPhases.append($0.phase) }

        let initial = handler.handleVoiceNote(
            audioData: Data("fake-aac".utf8),
            metadata: WatchVoiceNoteMetadata(requestID: "req-live", target: .newChat(profile: "research"), durationSeconds: 2.0, expectedServerKey: keyA)
        )
        guard case .turn(let started) = initial else { return XCTFail("Expected initial turn") }
        XCTAssertEqual(started.phase, .transcribing)

        await handler.waitForTurn(requestID: "req-live")

        let polled = await handler.handle(.pollTurn(requestID: "req-live"))
        guard case .turn(let finished) = polled else { return XCTFail("Expected completed turn") }
        XCTAssertEqual(finished.phase, .completed)
        XCTAssertEqual(finished.transcript, "Summarize my day")
        XCTAssertEqual(finished.replyText, "You have two meetings today.")
        XCTAssertEqual(finished.sessionKey, "created-session-1")
        XCTAssertEqual(wire.submittedPrompts, ["Summarize my day"])
        XCTAssertEqual(HermesHostFixture.count("/api/audio/transcribe"), 1)
        XCTAssertTrue(observedPhases.contains(.transcribing))
        XCTAssertTrue(observedPhases.contains(.sending))
        XCTAssertTrue(observedPhases.contains(.thinking))
        XCTAssertEqual(observedPhases.last, .completed)
    }

    func testVoiceNoteSurfacesWaitingForInputOnApprovalRequestAndCompletesAfterResolution() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let wire = WatchRelayMockWire()
        wire.onPromptSubmit = { [weak wire] runtime, _ in
            Task { @MainActor in
                wire?.emit(seq: 1, sessionID: runtime, type: "message.start", payload: .object(["turn_id": .string("t1")]))
                wire?.emit(seq: 2, sessionID: runtime, type: "message.interim", payload: .object(["text": .string("Let me run a quick check.")]))
                wire?.emit(seq: 3, sessionID: runtime, type: "approval.request", payload: .object(["prompt_id": .string("apr-1")]))
                wire?.emit(seq: 4, sessionID: runtime, type: "approval.settled", payload: .object(["prompt_id": .string("apr-1")]))
                wire?.emit(seq: 5, sessionID: runtime, type: "message.complete", payload: .object(["status": .string("ok"), "text": .string("The command returned: 1.")]))
                wire?.emit(seq: 6, sessionID: runtime, type: "session.info", payload: .object(["running": .bool(false)]))
            }
        }

        var updates: [WatchTurnStatus] = []
        let handler = WatchRelayHandler(
            contextProvider: { .ready(server: self.serverA, serverKey: keyA, serverTitle: "Home", connection: self.connectionA) },
            makeWire: { _, _, _ in wire },
            transcribeAudio: { _, _, _, _, _ in TranscribeResponse(ok: true, transcript: "Run a check", error: nil) }
        )
        handler.onTurnUpdated = { updates.append($0) }

        _ = handler.handleVoiceNote(
            audioData: Data("fake-aac".utf8),
            metadata: WatchVoiceNoteMetadata(requestID: "req-apr", target: .session(profile: "default", sessionKey: "s-1"), durationSeconds: 2.0)
        )
        await handler.waitForTurn(requestID: "req-apr")

        let waiting = updates.first(where: { $0.phase == .waitingForInput })
        XCTAssertEqual(waiting?.replyText, "Let me run a quick check.")
        let final = updates.last
        XCTAssertEqual(final?.phase, .completed)
        XCTAssertEqual(final?.replyText, "The command returned: 1.")
    }

    func testVoiceNoteFailsClearlyOnEmptyTranscriptWithoutSubmittingTurn() async {
        let keyA = BotHistoryCache.Scope.key(serverA)
        let wire = WatchRelayMockWire()
        let handler = WatchRelayHandler(
            contextProvider: { .ready(server: self.serverA, serverKey: keyA, serverTitle: "Home", connection: self.connectionA) },
            makeWire: { _, _, _ in wire },
            transcribeAudio: { _, _, _, _, _ in TranscribeResponse(ok: true, transcript: "   ", error: nil) }
        )

        _ = handler.handleVoiceNote(
            audioData: Data("quiet".utf8),
            metadata: WatchVoiceNoteMetadata(requestID: "req-empty", target: .newChat(profile: "default"), durationSeconds: 1.0)
        )
        await handler.waitForTurn(requestID: "req-empty")

        let polled = await handler.handle(.pollTurn(requestID: "req-empty"))
        guard case .turn(let status) = polled else { return XCTFail("Expected failed turn") }
        XCTAssertEqual(status.phase, .failed)
        XCTAssertEqual(status.error?.code, .emptyTranscript)
        XCTAssertTrue(wire.submittedPrompts.isEmpty)
    }
}

@MainActor private final class WatchRelayMockWire: BotTransport {
    var replayEpoch: String? = "epoch-1"
    var onEvent: ((BotJSON) -> Void)?
    var onDisconnect: ((Error) -> Void)?
    var profilesReply: BotJSON = .object(["profiles": .array([])])
    var activeProfile = "default"
    var pages: [String: HermesSessionPage] = [:]
    var botChatRows: [String: [BotJSON]] = [:]
    var messages: [String: [BotJSON]] = [:]
    var activeSessions: [BotJSON] = []
    var submittedPrompts: [String] = []
    var onPromptSubmit: ((String, String) -> Void)?

    private var currentKey = "created-session-1"
    private let runtimeID = "runtime-1"

    func connect() async throws {}
    func close() {}

    func currentProfile() async throws -> String { activeProfile }

    func sessionPage(profile: String, offset: Int, archived: Bool) async throws -> HermesSessionPage {
        pages[profile] ?? HermesSessionPage(rows: [])
    }

    func sessionMessages(_ key: String, profile: String, offset: Int?) async throws -> [BotJSON]? {
        messages[key]
    }

    func emit(seq: Int, sessionID: String, type: String, payload: BotJSON) {
        onEvent?(.object([
            "seq": .number(Double(seq)),
            "session_id": .string(sessionID),
            "type": .string(type),
            "payload": payload
        ]))
    }

    func call(_ call: HermesCall, validateDispatch: (() throws -> Void)?) async throws -> BotJSON {
        try validateDispatch?()
        switch call {
        case .profilesList:
            return profilesReply
        case .sessionList(let profile):
            return .object(["sessions": .array(botChatRows[profile] ?? [])])
        case .sessionActiveList:
            return .object(["sessions": .array(activeSessions)])
        case .sessionNew:
            currentKey = "created-session-1"
            return .object(["session_id": .string(runtimeID), "stored_session_id": .string(currentKey)])
        case .sessionCreate:
            currentKey = "bot-created-1"
            return .object(["session_id": .string(runtimeID), "stored_session_id": .string(currentKey)])
        case .sessionTitle:
            return .object(["ok": .bool(true)])
        case .sessionResume(_, let sessionID, _):
            let resolved = sessionID.isEmpty ? currentKey : sessionID
            currentKey = resolved
            return .object([
                "session_id": .string(runtimeID),
                "session_key": .string(resolved),
                "stored_session_id": .string(resolved),
                "running": .bool(false),
                "info": .object(["title": .string("Watch Chat"), "running": .bool(false)])
            ])
        case .sessionEventsSince:
            return .object(["latest_seq": .number(0), "epoch": .string("epoch-1"), "truncated": .bool(false), "events": .array([])])
        case .promptSubmit(let sessionID, let text, _, _, _):
            submittedPrompts.append(text)
            onPromptSubmit?(sessionID, text)
            return .object(["status": .string("streaming")])
        default:
            return .object(["ok": .bool(true)])
        }
    }
}
