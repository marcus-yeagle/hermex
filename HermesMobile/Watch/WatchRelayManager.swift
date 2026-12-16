import Foundation
import OSLog
import UIKit
import WatchConnectivity

@MainActor final class WatchRelayManager: NSObject {
    static let shared = WatchRelayManager()

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "HermesMobile", category: "WatchRelay")
    private weak var authManager: AuthManager?
    private lazy var handler: WatchRelayHandler = {
        let instance = WatchRelayHandler(contextProvider: { [weak self] in
            self?.resolveServerContext() ?? .notSignedIn
        })
        instance.onSnapshotChanged = { [weak self] snapshot in
            self?.pushApplicationContext(snapshot)
        }
        instance.onTurnUpdated = { [weak self] status in
            self?.pushTurnStatus(status)
        }
        return instance
    }()

    private var didActivateSession = false
    private var backgroundTasks: [String: UIBackgroundTaskIdentifier] = [:]
    private var autoRefreshedServerKey: String?
    private var autoRefreshTask: Task<Void, Never>?

    func start(authManager: AuthManager) {
        self.authManager = authManager
        activateSessionIfSupported()
        let snapshot = handler.syncServerContext()
        scheduleAutoRefreshIfNeeded(for: snapshot)
    }

    func syncAuthState() {
        let snapshot = handler.syncServerContext()
        scheduleAutoRefreshIfNeeded(for: snapshot)
    }

    func publishBots(_ profiles: [BotProfile], server: URL) {
        handler.updateBots(profiles, server: server)
    }

    func publishRecentChats(_ sessions: [SessionSummary], defaultProfile: String?, server: URL) {
        handler.updateRecentChats(sessions, defaultProfile: defaultProfile, server: server)
    }

    private func activateSessionIfSupported() {
        guard !didActivateSession, WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        didActivateSession = true
    }

    private func resolveServerContext() -> WatchRelayServerContext {
        guard let authManager else { return .notSignedIn }
        guard case .loggedIn(let server) = authManager.state else { return .notSignedIn }
        guard authManager.kind(of: server) == .hermes else { return .unsupportedServer }
        guard let connection = try? BotConnectionStore(keychain: authManager.keychain).load(server: server) else {
            return .notSignedIn
        }
        let serverKey = BotHistoryCache.Scope.key(server)
        let registryTitle = BotWidgetPublisher.registryTitle(for: server)
        let title = (registryTitle == nil || registryTitle == String(localized: "Server")) ? "Hermex" : registryTitle!
        return .ready(server: server, serverKey: serverKey, serverTitle: title, connection: connection)
    }

    private func scheduleAutoRefreshIfNeeded(for snapshot: WatchRelaySnapshot) {
        guard snapshot.serverState == .ready, let serverKey = snapshot.serverKey else {
            autoRefreshTask?.cancel()
            autoRefreshTask = nil
            autoRefreshedServerKey = nil
            return
        }
        guard snapshot.bots.isEmpty, autoRefreshedServerKey != serverKey else { return }
        autoRefreshTask?.cancel()
        autoRefreshedServerKey = serverKey
        autoRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.handler.handle(.refreshSnapshot)
        }
    }

    private func pushApplicationContext(_ snapshot: WatchRelaySnapshot) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        guard let payload = try? WatchRelayCodec.encodeDictionary(snapshot, key: WatchRelayProtocol.applicationContextKey) else {
            return
        }
        do {
            try session.updateApplicationContext(payload)
        } catch {
            logger.error("Failed to update watch application context")
        }
    }

    private func pushTurnStatus(_ status: WatchTurnStatus) {
        if status.phase.isTerminal {
            endBackgroundTask(for: status.requestID)
        }
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        guard let payload = try? WatchRelayCodec.encodeDictionary(status, key: WatchRelayProtocol.turnUpdatePayloadKey) else {
            return
        }
        session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
    }

    private func beginBackgroundTask(for requestID: String) {
        guard backgroundTasks[requestID] == nil else { return }
        var identifier: UIBackgroundTaskIdentifier = .invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "HermexWatchRelay") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundTask(for: requestID)
            }
        }
        if identifier != .invalid {
            backgroundTasks[requestID] = identifier
        }
    }

    private func endBackgroundTask(for requestID: String) {
        guard let identifier = backgroundTasks.removeValue(forKey: requestID), identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

extension WatchRelayManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        guard activationState == .activated else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = self.handler.syncServerContext()
            self.pushApplicationContext(snapshot)
            self.scheduleAutoRefreshIfNeeded(for: snapshot)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pushApplicationContext(self.handler.currentSnapshot)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let decodedRequest: WatchRelayRequest?
        do {
            decodedRequest = try WatchRelayCodec.decodeDictionary(
                WatchRelayRequest.self,
                from: message,
                key: WatchRelayProtocol.requestPayloadKey
            )
        } catch {
            decodedRequest = nil
        }

        guard let request = decodedRequest else {
            let failure = WatchRelayResponse.error(WatchRelayErrorPayload(
                code: .invalidRequest,
                message: String(localized: "Unrecognized watch request.")
            ))
            let dictionary = (try? WatchRelayCodec.encodeDictionary(failure, key: WatchRelayProtocol.responsePayloadKey)) ?? [:]
            replyHandler(dictionary)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else {
                replyHandler([:])
                return
            }
            if case .sendVoiceNote(let metadata, _) = request {
                self.beginBackgroundTask(for: metadata.requestID)
            }
            let response = await self.handler.handle(request)
            let dictionary = (try? WatchRelayCodec.encodeDictionary(response, key: WatchRelayProtocol.responsePayloadKey)) ?? [:]
            replyHandler(dictionary)
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let metadata = try? WatchRelayCodec.decodeDictionary(
            WatchVoiceNoteMetadata.self,
            from: file.metadata ?? [:],
            key: WatchRelayProtocol.voiceMetadataKey
        ) else { return }

        let size = (try? file.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= WatchRelayProtocol.maxVoiceFileBytes,
              let audioData = try? Data(contentsOf: file.fileURL) else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.beginBackgroundTask(for: metadata.requestID)
            let response = self.handler.handleVoiceNote(audioData: audioData, metadata: metadata)
            if case .error(let payload) = response {
                let failed = WatchTurnStatus(
                    requestID: metadata.requestID,
                    phase: .failed,
                    profile: metadata.target.profile,
                    sessionKey: metadata.target.sessionKey,
                    error: payload
                )
                self.pushTurnStatus(failed)
            }
        }
    }
}
