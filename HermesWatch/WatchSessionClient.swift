import Foundation
import Observation
import WatchConnectivity
import WatchKit

@MainActor
@Observable
final class WatchSessionClient: NSObject {
    enum StatusIssue: Equatable {
        case none
        case phoneUnreachable
        case notSignedIn
        case unsupportedServer
        case serverError(String)
    }

    private(set) var activationState: WCSessionActivationState = .notActivated
    private(set) var isCompanionAppInstalled = true
    private(set) var isPhoneReachable = false
    private(set) var didFailPhoneReachability = false
    private(set) var snapshot = WatchRelaySnapshot()
    private(set) var isRefreshingSnapshot = false
    private(set) var snapshotError: String?
    private(set) var activeTurn: WatchTurnStatus?
    private(set) var turnError: WatchRelayErrorPayload?

    @ObservationIgnored private var didActivate = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFileTransferRequestID: String?
    @ObservationIgnored private var pendingFileTransferStartedAt: Date?
    @ObservationIgnored private var pendingFileURLs: [String: URL] = [:]
    @ObservationIgnored private var lastTerminalAlertedID: String?

    var defaultProfile: String {
        snapshot.defaultProfile ?? snapshot.bots.first?.id ?? "default"
    }

    var statusIssue: StatusIssue {
        if (activationState == .activated && !isPhoneReachable) || didFailPhoneReachability {
            return .phoneUnreachable
        }
        switch snapshot.serverState {
        case .notSignedIn:
            return .notSignedIn
        case .unsupportedServer:
            return .unsupportedServer
        case .ready, .unknown:
            if let snapshotError, !snapshotError.isEmpty {
                return .serverError(snapshotError)
            }
            return .none
        }
    }

    var canSendToPhone: Bool {
        activationState == .activated && isPhoneReachable && !didFailPhoneReachability && snapshot.serverState == .ready
    }

    func activate() {
        guard !didActivate, WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        didActivate = true
        syncSessionState(session)
        applyContext(session.receivedApplicationContext)
    }

    func sceneDidBecomeActive() {
        activate()
        if WCSession.isSupported() {
            syncSessionState(WCSession.default)
            applyContext(WCSession.default.receivedApplicationContext)
        }
        if isPhoneReachable {
            Task { await refreshSnapshot() }
            if let turn = activeTurn, !turn.phase.isTerminal {
                startPolling(requestID: turn.requestID)
            }
        }
    }

    func sceneDidLeaveActive() {
        stopPolling()
    }

    func refreshSnapshot() async {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        syncSessionState(session)
        guard session.activationState == .activated, session.isReachable else {
            return
        }
        isRefreshingSnapshot = true
        snapshotError = nil
        defer { isRefreshingSnapshot = false }
        do {
            let response = try await sendRequest(.refreshSnapshot, timeoutSeconds: 8)
            didFailPhoneReachability = false
            switch response {
            case .snapshot(let fresh):
                snapshot = fresh
                snapshotError = nil
            case .error(let payload):
                snapshotError = payload.message
            case .messages, .turn:
                break
            }
        } catch {
            didFailPhoneReachability = true
        }
    }

    func fetchMessages(for target: WatchChatTarget, limit: Int = WatchRelayProtocol.maxMessagesPerFetch) async -> Result<WatchMessagesPayload, WatchRelayErrorPayload> {
        guard WCSession.isSupported() else {
            return .failure(WatchRelayErrorPayload(code: .serverError, message: String(localized: "WatchConnectivity is unavailable.")))
        }
        let session = WCSession.default
        syncSessionState(session)
        guard session.activationState == .activated, session.isReachable else {
            return .failure(WatchRelayErrorPayload(
                code: .serverError,
                message: String(localized: "iPhone is unreachable. Bring your iPhone nearby and try again.")
            ))
        }
        do {
            let response = try await sendRequest(.fetchMessages(target: target, limit: limit))
            switch response {
            case .messages(let payload):
                return .success(payload)
            case .error(let payload):
                return .failure(payload)
            case .snapshot, .turn:
                return .failure(WatchRelayErrorPayload(
                    code: .serverError,
                    message: String(localized: "Unexpected reply from iPhone.")
                ))
            }
        } catch {
            return .failure(WatchRelayErrorPayload(
                code: .serverError,
                message: String(localized: "Couldn’t load messages from iPhone.")
            ))
        }
    }

    func sendVoiceNote(clip: WatchVoiceRecorder.RecordedClip, target: WatchChatTarget) async {
        stopPolling()
        turnError = nil
        guard WCSession.isSupported() else {
            cleanupFile(clip.fileURL)
            turnError = WatchRelayErrorPayload(code: .serverError, message: String(localized: "WatchConnectivity is unavailable."))
            return
        }
        let session = WCSession.default
        syncSessionState(session)
        guard session.activationState == .activated, session.isReachable else {
            cleanupFile(clip.fileURL)
            turnError = WatchRelayErrorPayload(
                code: .serverError,
                message: String(localized: "iPhone is unreachable. Bring your iPhone nearby and try again.")
            )
            WKInterfaceDevice.current().play(.failure)
            return
        }
        if snapshot.serverState == .notSignedIn {
            cleanupFile(clip.fileURL)
            turnError = WatchRelayErrorPayload(
                code: .notSignedIn,
                message: String(localized: "Sign in to a Hermes server in Hermex on iPhone.")
            )
            WKInterfaceDevice.current().play(.failure)
            return
        }
        if snapshot.serverState == .unsupportedServer {
            cleanupFile(clip.fileURL)
            turnError = WatchRelayErrorPayload(
                code: .unsupportedServer,
                message: String(localized: "Switch to a Hermes server in Hermex on iPhone.")
            )
            WKInterfaceDevice.current().play(.failure)
            return
        }

        let requestID = UUID().uuidString
        let metadata = WatchVoiceNoteMetadata(
            requestID: requestID,
            target: target,
            mimeType: "audio/m4a",
            durationSeconds: clip.duration,
            expectedServerKey: snapshot.serverKey
        )
        let optimistic = WatchTurnStatus(
            requestID: requestID,
            phase: .transcribing,
            profile: target.profile,
            sessionKey: target.sessionKey
        )
        activeTurn = optimistic

        if clip.data.count <= WatchRelayProtocol.maxInlineVoiceBytes {
            cleanupFile(clip.fileURL)
            do {
                let response = try await sendRequest(.sendVoiceNote(metadata: metadata, audioData: clip.data))
                handleVoiceResponse(response, requestID: requestID)
            } catch {
                activeTurn = nil
                turnError = WatchRelayErrorPayload(
                    code: .serverError,
                    message: String(localized: "Couldn’t send voice note to iPhone.")
                )
                WKInterfaceDevice.current().play(.failure)
            }
        } else {
            guard let metadataDictionary = try? WatchRelayCodec.encodeDictionary(metadata, key: WatchRelayProtocol.voiceMetadataKey) else {
                cleanupFile(clip.fileURL)
                activeTurn = nil
                turnError = WatchRelayErrorPayload(code: .invalidRequest, message: String(localized: "Couldn’t prepare voice note."))
                return
            }
            pendingFileTransferRequestID = requestID
            pendingFileTransferStartedAt = Date()
            pendingFileURLs[requestID] = clip.fileURL
            session.transferFile(clip.fileURL, metadata: metadataDictionary)
            startPolling(requestID: requestID)
        }
    }

    func clearActiveTurn() {
        stopPolling()
        activeTurn = nil
        turnError = nil
    }

    private func handleVoiceResponse(_ response: WatchRelayResponse, requestID: String) {
        switch response {
        case .turn(let status):
            applyTurnStatus(status)
            if !status.phase.isTerminal {
                startPolling(requestID: requestID)
            }
        case .error(let payload):
            activeTurn = nil
            turnError = payload
            WKInterfaceDevice.current().play(.failure)
        case .snapshot, .messages:
            break
        }
    }

    private func startPolling(requestID: String) {
        stopPolling()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard self.activeTurn?.requestID == requestID, self.activeTurn?.phase.isTerminal != true else {
                    return
                }
                guard self.isPhoneReachable else { continue }
                await self.pollOnce(requestID: requestID)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func pollOnce(requestID: String) async {
        do {
            let response = try await sendRequest(.pollTurn(requestID: requestID))
            switch response {
            case .turn(let status):
                if pendingFileTransferRequestID == requestID {
                    pendingFileTransferRequestID = nil
                    pendingFileTransferStartedAt = nil
                }
                applyTurnStatus(status)
            case .error(let payload):
                if payload.code == .turnNotFound,
                   pendingFileTransferRequestID == requestID,
                   let started = pendingFileTransferStartedAt,
                   Date().timeIntervalSince(started) < 20 {
                    return
                }
                stopPolling()
                activeTurn = nil
                turnError = payload
                WKInterfaceDevice.current().play(.failure)
            case .snapshot, .messages:
                break
            }
        } catch {
            return
        }
    }

    private func applyTurnStatus(_ status: WatchTurnStatus) {
        guard activeTurn == nil || activeTurn?.requestID == status.requestID else { return }
        let previousPhase = activeTurn?.phase
        activeTurn = status
        if let error = status.error {
            turnError = error
        } else if status.phase != .failed {
            turnError = nil
        }
        if status.phase.isTerminal {
            stopPolling()
            if lastTerminalAlertedID != status.requestID {
                lastTerminalAlertedID = status.requestID
                WKInterfaceDevice.current().play(status.phase == .completed ? .success : .failure)
            }
        } else if status.phase == .waitingForInput, previousPhase != .waitingForInput {
            WKInterfaceDevice.current().play(.notification)
        }
    }

    private func sendRequest(_ request: WatchRelayRequest, timeoutSeconds: TimeInterval = 12) async throws -> WatchRelayResponse {
        let payload = try WatchRelayCodec.encodeDictionary(request, key: WatchRelayProtocol.requestPayloadKey)
        return try await withCheckedThrowingContinuation { continuation in
            let gate = WatchContinuationGate(continuation)
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                timer.cancel()
                gate.resume(throwing: URLError(.timedOut))
            }
            timer.resume()

            WCSession.default.sendMessage(payload, replyHandler: { reply in
                timer.cancel()
                do {
                    guard let decoded = try WatchRelayCodec.decodeDictionary(
                        WatchRelayResponse.self,
                        from: reply,
                        key: WatchRelayProtocol.responsePayloadKey
                    ) else {
                        gate.resume(throwing: CocoaError(.coderReadCorrupt))
                        return
                    }
                    gate.resume(returning: decoded)
                } catch {
                    gate.resume(throwing: error)
                }
            }, errorHandler: { error in
                timer.cancel()
                gate.resume(throwing: error)
            })
        }
    }

    private func syncSessionState(_ session: WCSession) {
        activationState = session.activationState
        isCompanionAppInstalled = session.isCompanionAppInstalled
        isPhoneReachable = session.isReachable
    }

    private func applyContext(_ context: [String: Any]) {
        guard let decoded = try? WatchRelayCodec.decodeDictionary(
            WatchRelaySnapshot.self,
            from: context,
            key: WatchRelayProtocol.applicationContextKey
        ) else { return }
        snapshot = decoded
        didFailPhoneReachability = false
        if decoded.serverState != .ready {
            snapshotError = nil
        }
    }

    private func cleanupFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

extension WatchSessionClient: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.syncSessionState(session)
            self.applyContext(session.receivedApplicationContext)
            if activationState == .activated, session.isReachable {
                await self.refreshSnapshot()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.syncSessionState(session)
            if session.isReachable {
                self.didFailPhoneReachability = false
                await self.refreshSnapshot()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor [weak self] in
            self?.applyContext(applicationContext)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let status = try? WatchRelayCodec.decodeDictionary(
            WatchTurnStatus.self,
            from: message,
            key: WatchRelayProtocol.turnUpdatePayloadKey
        ) else { return }
        Task { @MainActor [weak self] in
            self?.applyTurnStatus(status)
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let requestID = (try? WatchRelayCodec.decodeDictionary(
            WatchVoiceNoteMetadata.self,
            from: fileTransfer.file.metadata ?? [:],
            key: WatchRelayProtocol.voiceMetadataKey
        ))?.requestID
        Task { @MainActor [weak self] in
            guard let self, let requestID else { return }
            if let localURL = self.pendingFileURLs.removeValue(forKey: requestID) {
                self.cleanupFile(localURL)
            }
            if error != nil, self.activeTurn?.requestID == requestID, self.activeTurn?.phase.isTerminal != true {
                self.stopPolling()
                self.activeTurn = nil
                self.turnError = WatchRelayErrorPayload(
                    code: .serverError,
                    message: String(localized: "Couldn’t send voice note to iPhone.")
                )
                WKInterfaceDevice.current().play(.failure)
            }
        }
    }
}

private final class WatchContinuationGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Value) {
        lock.lock()
        let next = continuation
        continuation = nil
        lock.unlock()
        next?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let next = continuation
        continuation = nil
        lock.unlock()
        next?.resume(throwing: error)
    }
}
