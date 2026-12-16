import Foundation

@MainActor final class WatchHermesTurnRunner: HermesConversationOwner {
    struct Update: Equatable, Sendable {
        var phase: WatchTurnPhase
        var sessionKey: String?
        var chatTitle: String?
        var replyText: String?
        var errorMessage: String?
    }

    private let conversation: HermesConversation
    private let promptText: String
    private let timeout: Duration
    private let onUpdate: @MainActor (Update) -> Void

    private var attachContinuation: CheckedContinuation<String, Error>?
    private var finishContinuation: CheckedContinuation<Update, Error>?
    private var hasSubmittedPrompt = false
    private var sawTurnStart = false
    private var sawCompletion = false
    private var completedStatus: String?
    private var hostRunning = false
    private var streamedReply = ""
    private var interimReply = ""
    private var finalReply: String?
    private var chatTitle: String?
    private var pendingErrorMessage: String?
    private var isWaitingForInput = false
    private var isSettled = false
    private var timeoutTask: Task<Void, Never>?

    init(
        server: URL,
        connection: BotConnection,
        target: ConversationTarget,
        wire: any BotTransport,
        promptText: String,
        timeout: Duration = .seconds(180),
        onUpdate: @escaping @MainActor (Update) -> Void
    ) {
        self.conversation = HermesConversation(server: server, connection: connection, target: target, wire: wire)
        self.promptText = promptText
        self.timeout = timeout
        self.onUpdate = onUpdate
        self.conversation.owner = self
    }

    func run() async throws -> Update {
        defer {
            timeoutTask?.cancel()
            timeoutTask = nil
            conversation.suspend()
        }
        startTimeout()
        let runtime = try await attachAndWait()
        try Task.checkCancellation()
        let attempt = conversation.generation
        let submitReply = try await conversation.write(
            .promptSubmit(sessionID: runtime, text: promptText, fence: conversation.fence),
            attempt: attempt,
            runtime: runtime
        )
        let status = submitReply["status"].text
        if status == "rejected" || status == "error" {
            let reason = submitReply["message"].text ?? String(localized: "Hermes could not accept that voice note.")
            throw WatchTurnRunnerError.rejected(reason)
        }
        hasSubmittedPrompt = true
        emitCurrent(phase: .thinking)
        let result = try await waitForFinish()
        if result.phase == .completed, (result.replyText ?? "").isEmpty, let key = result.sessionKey {
            if let fetched = await fetchLatestAssistantReply(sessionKey: key, profile: conversation.target.profile) {
                var enriched = result
                enriched.replyText = WatchRelayProtocol.truncated(fetched, limit: WatchRelayProtocol.maxReplyCharacters)
                onUpdate(enriched)
                return enriched
            }
        }
        return result
    }

    private func startTimeout() {
        let limit = timeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.fail(WatchTurnRunnerError.timedOut)
        }
    }

    private func attachAndWait() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                attachContinuation = continuation
                Task { @MainActor [weak self] in
                    await self?.conversation.activate()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.fail(CancellationError())
            }
        }
    }

    private func waitForFinish() async throws -> Update {
        if isSettled {
            if let pendingErrorMessage {
                throw WatchTurnRunnerError.failed(pendingErrorMessage)
            }
            return currentUpdate(phase: .completed)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                finishContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.fail(CancellationError())
            }
        }
    }

    private func fetchLatestAssistantReply(sessionKey: String, profile: String) async -> String? {
        guard let rows = try? await conversation.wire.sessionMessages(sessionKey, profile: profile, offset: 0) else {
            return nil
        }
        let projected = HermesTranscriptProjection.project(rows, root: sessionKey)
        return projected.messages.last(where: { $0.role == "assistant" })?.content
    }

    private var visibleReplyText: String? {
        let text = finalReply ?? (streamedReply.isEmpty ? interimReply : streamedReply)
        return WatchRelayProtocol.truncated(text, limit: WatchRelayProtocol.maxReplyCharacters)
    }

    private func currentUpdate(phase: WatchTurnPhase, errorMessage: String? = nil) -> Update {
        Update(
            phase: phase,
            sessionKey: conversation.storedKey,
            chatTitle: chatTitle,
            replyText: visibleReplyText,
            errorMessage: errorMessage
        )
    }

    private func emitCurrent(phase: WatchTurnPhase, errorMessage: String? = nil) {
        onUpdate(currentUpdate(phase: phase, errorMessage: errorMessage))
    }

    private func complete() {
        guard !isSettled else { return }
        isSettled = true
        if completedStatus == "error", let message = pendingErrorMessage {
            let update = currentUpdate(phase: .failed, errorMessage: message)
            onUpdate(update)
            finishContinuation?.resume(returning: update)
            finishContinuation = nil
            return
        }
        if completedStatus == "error" {
            let fallback = String(localized: "The Hermes turn failed.")
            let update = currentUpdate(phase: .failed, errorMessage: fallback)
            onUpdate(update)
            finishContinuation?.resume(returning: update)
            finishContinuation = nil
            return
        }
        if completedStatus == "interrupted" {
            let update = currentUpdate(phase: .failed, errorMessage: String(localized: "The response was stopped."))
            onUpdate(update)
            finishContinuation?.resume(returning: update)
            finishContinuation = nil
            return
        }
        let update = currentUpdate(phase: .completed)
        onUpdate(update)
        finishContinuation?.resume(returning: update)
        finishContinuation = nil
    }

    private func fail(_ error: Error) {
        if let attach = attachContinuation {
            attachContinuation = nil
            attach.resume(throwing: error)
        }
        guard !isSettled else { return }
        isSettled = true
        if let finish = finishContinuation {
            finishContinuation = nil
            finish.resume(throwing: error)
        }
    }

    func conversationDidReset() {}

    func conversationDidReplay(_ reply: BotJSON, frames: [BotJSON]) {}

    func conversationDidReadSnapshot(_ snapshot: BotJSON, runtime: String, attempt: Int) async throws {
        if let title = snapshot["info"]["title"].text, !title.isEmpty {
            chatTitle = title
        }
        hostRunning = snapshot["running"].flag ?? snapshot["info"]["running"].flag ?? false
    }

    func conversationDidConnect(runtime: String, attempt: Int) async throws {
        if let attach = attachContinuation {
            attachContinuation = nil
            attach.resume(returning: runtime)
        }
    }

    func conversationDidFailToAttach(_ error: Error) {
        fail(error)
    }

    func conversation(didReceive frame: BotJSON, afterGap: Bool) {
        guard hasSubmittedPrompt, !isSettled else { return }
        let type = frame["type"].text ?? ""
        let payload = frame["payload"]
        switch type {
        case "message.start":
            sawTurnStart = true
            hostRunning = true
            isWaitingForInput = false
            emitCurrent(phase: .thinking)
        case "message.delta":
            if let text = payload["text"].text, !text.isEmpty {
                sawTurnStart = true
                isWaitingForInput = false
                streamedReply += text
                emitCurrent(phase: .thinking)
            }
        case "message.interim":
            if payload["already_streamed"].flag != true, let text = payload["text"].text, !text.isEmpty {
                sawTurnStart = true
                if interimReply.isEmpty {
                    interimReply = text
                } else {
                    interimReply += "\n\n" + text
                }
                emitCurrent(phase: isWaitingForInput ? .waitingForInput : .thinking)
            }
        case "session.title":
            if let title = payload["title"].text, !title.isEmpty {
                chatTitle = title
            }
        case "approval.request", "clarify.request":
            isWaitingForInput = true
            emitCurrent(phase: .waitingForInput)
        case "approval.settled", "clarify.settled", "request.cancel":
            if isWaitingForInput {
                isWaitingForInput = false
                emitCurrent(phase: .thinking)
            }
        case "message.complete":
            if frame["admission_id"].text != nil, frame["execution_generation"] == .null { return }
            sawCompletion = true
            completedStatus = payload["status"].text
            if let text = payload["text"].text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if streamedReply.isEmpty {
                    finalReply = text
                } else if text.count >= streamedReply.count {
                    finalReply = text
                }
            }
            if !hostRunning {
                complete()
            }
        case "session.info":
            if let title = payload["title"].text, !title.isEmpty {
                chatTitle = title
            }
            conversation.adoptStoredKey(payload["stored_session_id"].text)
            if let running = payload["running"].flag {
                hostRunning = running
                if !running, sawCompletion || (sawTurnStart && pendingErrorMessage != nil) {
                    complete()
                }
            }
        case "error":
            if let message = payload["message"].text, !message.isEmpty {
                pendingErrorMessage = message
            }
            completedStatus = "error"
            if !sawTurnStart || !hostRunning {
                complete()
            }
        default:
            break
        }
    }

    func conversation(didReceiveRequest envelope: BotJSON) {
        guard hasSubmittedPrompt, !isSettled else { return }
        let method = envelope["method"].text ?? ""
        guard method != "theme.apply", method != "theme.pick", method != "tour" else { return }
        isWaitingForInput = true
        emitCurrent(phase: .waitingForInput)
    }

    func conversationDidLoseFrames() {
        guard hasSubmittedPrompt, !isSettled else { return }
        fail(BotFailure.transport)
    }

    func conversationDidDisconnect(_ failure: BotFailure, retrying: Bool) {
        if !retrying {
            fail(failure)
        }
    }
}

enum WatchTurnRunnerError: Error, LocalizedError, Equatable {
    case rejected(String)
    case failed(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .rejected(let message), .failed(let message):
            return message
        case .timedOut:
            return String(localized: "Timed out waiting for a reply from Hermes.")
        }
    }
}
