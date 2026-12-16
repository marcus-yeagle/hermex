import Foundation

enum WatchRelayProtocol {
    static let currentVersion = 1
    static let maxSnapshotBytes = 48 * 1024
    static let maxInlineVoiceBytes = 40 * 1024
    static let maxVoiceFileBytes = 2 * 1024 * 1024
    static let maxBots = 30
    static let maxRecentChats = 25
    static let maxMessagesPerFetch = 24
    static let maxPreviewCharacters = 160
    static let maxMessageCharacters = 4_000
    static let maxReplyCharacters = 8_000
    static let maxVoiceDurationSeconds: TimeInterval = 60
    static let minVoiceDurationSeconds: TimeInterval = 0.5
    static let applicationContextKey = "watchSnapshot"
    static let requestPayloadKey = "watchRequest"
    static let responsePayloadKey = "watchResponse"
    static let voiceMetadataKey = "watchVoiceNote"
    static let turnUpdatePayloadKey = "watchTurnUpdate"
    static let recordURLScheme = "hermex-watch"
    static let recordURLHost = "record"

    static var recordDeepLinkURL: URL { URL(string: "\(recordURLScheme)://\(recordURLHost)")! }

    static func isRecordDeepLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == recordURLScheme && url.host?.lowercased() == recordURLHost
    }

    static func truncated(_ text: String?, limit: Int) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(max(1, limit - 1))) + "…"
    }
}

enum WatchRelayServerState: String, Codable, Equatable, Sendable {
    case ready, notSignedIn, unsupportedServer, unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

struct WatchBotSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let subtitle: String?
    let lastActiveAt: Date?
    let canonicalSessionKey: String?
    let pinned: Bool

    init(id: String, name: String, subtitle: String? = nil, lastActiveAt: Date? = nil,
         canonicalSessionKey: String? = nil, pinned: Bool = false) {
        self.id = id; self.name = name; self.subtitle = subtitle
        self.lastActiveAt = lastActiveAt; self.canonicalSessionKey = canonicalSessionKey; self.pinned = pinned
    }

    enum CodingKeys: String, CodingKey { case id, name, subtitle, lastActiveAt, canonicalSessionKey, pinned }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        lastActiveAt = try c.decodeIfPresent(Date.self, forKey: .lastActiveAt)
        canonicalSessionKey = try c.decodeIfPresent(String.self, forKey: .canonicalSessionKey)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}

struct WatchChatSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let sessionKey: String
    let profile: String
    let title: String
    let preview: String?
    let lastActiveAt: Date?
    let isBotChat: Bool

    init(sessionKey: String, profile: String, title: String, preview: String? = nil,
         lastActiveAt: Date? = nil, isBotChat: Bool = false) {
        self.id = "\(profile)|\(sessionKey)"; self.sessionKey = sessionKey; self.profile = profile
        self.title = title; self.preview = preview; self.lastActiveAt = lastActiveAt; self.isBotChat = isBotChat
    }

    enum CodingKeys: String, CodingKey { case id, sessionKey, profile, title, preview, lastActiveAt, isBotChat }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionKey = try c.decode(String.self, forKey: .sessionKey)
        profile = try c.decode(String.self, forKey: .profile)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? "\(profile)|\(sessionKey)"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        preview = try c.decodeIfPresent(String.self, forKey: .preview)
        lastActiveAt = try c.decodeIfPresent(Date.self, forKey: .lastActiveAt)
        isBotChat = try c.decodeIfPresent(Bool.self, forKey: .isBotChat) ?? false
    }
}

struct WatchRelaySnapshot: Codable, Equatable, Sendable {
    var version: Int
    var serverState: WatchRelayServerState
    var serverKey: String?
    var serverTitle: String?
    var defaultProfile: String?
    var bots: [WatchBotSummary]
    var recentChats: [WatchChatSummary]
    var updatedAt: Date

    init(version: Int = WatchRelayProtocol.currentVersion, serverState: WatchRelayServerState = .notSignedIn,
         serverKey: String? = nil, serverTitle: String? = nil, defaultProfile: String? = nil,
         bots: [WatchBotSummary] = [], recentChats: [WatchChatSummary] = [], updatedAt: Date = Date()) {
        self.version = version; self.serverState = serverState; self.serverKey = serverKey
        self.serverTitle = serverTitle; self.defaultProfile = defaultProfile
        self.bots = bots; self.recentChats = recentChats; self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case version, serverState, serverKey, serverTitle, defaultProfile, bots, recentChats, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? WatchRelayProtocol.currentVersion
        serverState = try c.decodeIfPresent(WatchRelayServerState.self, forKey: .serverState) ?? .unknown
        serverKey = try c.decodeIfPresent(String.self, forKey: .serverKey)
        serverTitle = try c.decodeIfPresent(String.self, forKey: .serverTitle)
        defaultProfile = try c.decodeIfPresent(String.self, forKey: .defaultProfile)
        bots = try c.decodeIfPresent([WatchBotSummary].self, forKey: .bots) ?? []
        recentChats = try c.decodeIfPresent([WatchChatSummary].self, forKey: .recentChats) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    static func bounded(serverState: WatchRelayServerState, serverKey: String? = nil, serverTitle: String? = nil,
                        defaultProfile: String? = nil, bots: [WatchBotSummary] = [], recentChats: [WatchChatSummary] = [],
                        updatedAt: Date = Date(), maxBytes: Int = WatchRelayProtocol.maxSnapshotBytes) -> WatchRelaySnapshot {
        let trimmedBots = bots.prefix(WatchRelayProtocol.maxBots).map { bot in
            WatchBotSummary(
                id: bot.id,
                name: WatchRelayProtocol.truncated(bot.name, limit: 64) ?? bot.id,
                subtitle: WatchRelayProtocol.truncated(bot.subtitle, limit: WatchRelayProtocol.maxPreviewCharacters),
                lastActiveAt: bot.lastActiveAt,
                canonicalSessionKey: bot.canonicalSessionKey,
                pinned: bot.pinned
            )
        }
        var trimmedChats = recentChats.prefix(WatchRelayProtocol.maxRecentChats).map { chat in
            WatchChatSummary(
                sessionKey: chat.sessionKey,
                profile: chat.profile,
                title: WatchRelayProtocol.truncated(chat.title, limit: 80) ?? "",
                preview: WatchRelayProtocol.truncated(chat.preview, limit: WatchRelayProtocol.maxPreviewCharacters),
                lastActiveAt: chat.lastActiveAt,
                isBotChat: chat.isBotChat
            )
        }
        var candidate = WatchRelaySnapshot(
            serverState: serverState,
            serverKey: serverKey,
            serverTitle: WatchRelayProtocol.truncated(serverTitle, limit: 64),
            defaultProfile: defaultProfile,
            bots: Array(trimmedBots),
            recentChats: Array(trimmedChats),
            updatedAt: updatedAt
        )
        while let data = try? WatchRelayCodec.encode(candidate), data.count > maxBytes, !trimmedChats.isEmpty {
            trimmedChats.removeLast()
            candidate.recentChats = trimmedChats
        }
        var remainingBots = candidate.bots
        while let data = try? WatchRelayCodec.encode(candidate), data.count > maxBytes, !remainingBots.isEmpty {
            remainingBots.removeLast()
            candidate.bots = remainingBots
        }
        return candidate
    }
}

enum WatchChatTarget: Codable, Equatable, Hashable, Sendable {
    case newChat(profile: String)
    case botChat(profile: String)
    case session(profile: String, sessionKey: String)

    var profile: String {
        switch self {
        case .newChat(let profile), .botChat(let profile), .session(let profile, _): return profile
        }
    }

    var sessionKey: String? {
        if case .session(_, let key) = self { return key }
        return nil
    }

    enum CodingKeys: String, CodingKey { case kind, profile, sessionKey }
    private enum Kind: String, Codable { case newChat, botChat, session }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let profile = try c.decode(String.self, forKey: .profile)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .newChat: self = .newChat(profile: profile)
        case .botChat: self = .botChat(profile: profile)
        case .session: self = .session(profile: profile, sessionKey: try c.decode(String.self, forKey: .sessionKey))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .newChat(let profile):
            try c.encode(Kind.newChat, forKey: .kind); try c.encode(profile, forKey: .profile)
        case .botChat(let profile):
            try c.encode(Kind.botChat, forKey: .kind); try c.encode(profile, forKey: .profile)
        case .session(let profile, let sessionKey):
            try c.encode(Kind.session, forKey: .kind); try c.encode(profile, forKey: .profile); try c.encode(sessionKey, forKey: .sessionKey)
        }
    }
}

struct WatchVoiceNoteMetadata: Codable, Equatable, Sendable {
    let requestID: String
    let target: WatchChatTarget
    let mimeType: String
    let durationSeconds: Double
    let expectedServerKey: String?

    init(requestID: String = UUID().uuidString, target: WatchChatTarget, mimeType: String = "audio/m4a",
         durationSeconds: Double, expectedServerKey: String? = nil) {
        self.requestID = requestID; self.target = target; self.mimeType = mimeType
        self.durationSeconds = durationSeconds; self.expectedServerKey = expectedServerKey
    }
}

enum WatchMessageRole: String, Codable, Equatable, Sendable {
    case user, assistant, other

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

struct WatchMessageItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let role: WatchMessageRole
    let text: String
    let timestamp: Date?

    init(id: String, role: WatchMessageRole, text: String, timestamp: Date? = nil) {
        self.id = id; self.role = role; self.text = text; self.timestamp = timestamp
    }
}

struct WatchMessagesPayload: Codable, Equatable, Sendable {
    let profile: String
    let sessionKey: String?
    let title: String?
    let messages: [WatchMessageItem]
    let isRunning: Bool

    init(profile: String, sessionKey: String?, title: String? = nil, messages: [WatchMessageItem], isRunning: Bool = false) {
        self.profile = profile; self.sessionKey = sessionKey; self.title = title
        self.messages = messages; self.isRunning = isRunning
    }
}

enum WatchTurnPhase: String, Codable, Equatable, Sendable {
    case transcribing, sending, thinking, waitingForInput, completed, failed, unknown

    var isTerminal: Bool { self == .completed || self == .failed }

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

enum WatchRelayErrorCode: String, Codable, Equatable, Sendable {
    case notSignedIn, unsupportedServer, serverChanged, serverError, emptyTranscript
    case transcriptionFailed, sessionNotFound, invalidRequest, turnNotFound, unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

struct WatchRelayErrorPayload: Codable, Equatable, Error, LocalizedError, Sendable {
    let code: WatchRelayErrorCode
    let message: String

    var errorDescription: String? { message }
}

struct WatchTurnStatus: Codable, Equatable, Sendable {
    let requestID: String
    var phase: WatchTurnPhase
    var profile: String
    var sessionKey: String?
    var chatTitle: String?
    var transcript: String?
    var replyText: String?
    var error: WatchRelayErrorPayload?
    var updatedAt: Date

    init(requestID: String, phase: WatchTurnPhase, profile: String, sessionKey: String? = nil,
         chatTitle: String? = nil, transcript: String? = nil, replyText: String? = nil,
         error: WatchRelayErrorPayload? = nil, updatedAt: Date = Date()) {
        self.requestID = requestID; self.phase = phase; self.profile = profile; self.sessionKey = sessionKey
        self.chatTitle = chatTitle; self.transcript = transcript; self.replyText = replyText
        self.error = error; self.updatedAt = updatedAt
    }
}

enum WatchRelayRequest: Codable, Equatable, Sendable {
    case refreshSnapshot
    case fetchMessages(target: WatchChatTarget, limit: Int)
    case sendVoiceNote(metadata: WatchVoiceNoteMetadata, audioData: Data)
    case pollTurn(requestID: String)

    enum CodingKeys: String, CodingKey { case action, target, limit, metadata, audioData, requestID }
    private enum Action: String, Codable { case refreshSnapshot, fetchMessages, sendVoiceNote, pollTurn }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Action.self, forKey: .action) {
        case .refreshSnapshot:
            self = .refreshSnapshot
        case .fetchMessages:
            self = .fetchMessages(
                target: try c.decode(WatchChatTarget.self, forKey: .target),
                limit: try c.decodeIfPresent(Int.self, forKey: .limit) ?? WatchRelayProtocol.maxMessagesPerFetch
            )
        case .sendVoiceNote:
            self = .sendVoiceNote(
                metadata: try c.decode(WatchVoiceNoteMetadata.self, forKey: .metadata),
                audioData: try c.decode(Data.self, forKey: .audioData)
            )
        case .pollTurn:
            self = .pollTurn(requestID: try c.decode(String.self, forKey: .requestID))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .refreshSnapshot:
            try c.encode(Action.refreshSnapshot, forKey: .action)
        case .fetchMessages(let target, let limit):
            try c.encode(Action.fetchMessages, forKey: .action); try c.encode(target, forKey: .target); try c.encode(limit, forKey: .limit)
        case .sendVoiceNote(let metadata, let audioData):
            try c.encode(Action.sendVoiceNote, forKey: .action); try c.encode(metadata, forKey: .metadata); try c.encode(audioData, forKey: .audioData)
        case .pollTurn(let requestID):
            try c.encode(Action.pollTurn, forKey: .action); try c.encode(requestID, forKey: .requestID)
        }
    }
}

enum WatchRelayResponse: Codable, Equatable, Sendable {
    case snapshot(WatchRelaySnapshot)
    case messages(WatchMessagesPayload)
    case turn(WatchTurnStatus)
    case error(WatchRelayErrorPayload)

    enum CodingKeys: String, CodingKey { case kind, snapshot, messages, turn, error }
    private enum Kind: String, Codable { case snapshot, messages, turn, error }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .snapshot: self = .snapshot(try c.decode(WatchRelaySnapshot.self, forKey: .snapshot))
        case .messages: self = .messages(try c.decode(WatchMessagesPayload.self, forKey: .messages))
        case .turn: self = .turn(try c.decode(WatchTurnStatus.self, forKey: .turn))
        case .error: self = .error(try c.decode(WatchRelayErrorPayload.self, forKey: .error))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let snapshot): try c.encode(Kind.snapshot, forKey: .kind); try c.encode(snapshot, forKey: .snapshot)
        case .messages(let messages): try c.encode(Kind.messages, forKey: .kind); try c.encode(messages, forKey: .messages)
        case .turn(let turn): try c.encode(Kind.turn, forKey: .kind); try c.encode(turn, forKey: .turn)
        case .error(let error): try c.encode(Kind.error, forKey: .kind); try c.encode(error, forKey: .error)
        }
    }
}

enum WatchRelayCodec {
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }

    static func encodeDictionary<T: Encodable>(_ value: T, key: String) throws -> [String: Any] {
        [key: try encode(value)]
    }

    static func decodeDictionary<T: Decodable>(_ type: T.Type, from dictionary: [String: Any], key: String) throws -> T? {
        guard let data = dictionary[key] as? Data else { return nil }
        return try decode(type, from: data)
    }
}
