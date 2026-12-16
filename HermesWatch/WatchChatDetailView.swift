import SwiftUI

struct WatchChatDetailView: View {
    let client: WatchSessionClient
    let target: WatchChatTarget
    let initialTitle: String
    let onRecordReply: (WatchChatTarget) -> Void

    @State private var payload: WatchMessagesPayload?
    @State private var error: WatchRelayErrorPayload?
    @State private var isLoading = false

    private var displayTitle: String {
        if let title = payload?.title, !title.isEmpty { return title }
        return initialTitle
    }

    private var assistantLabel: String {
        let profile = payload?.profile ?? target.profile
        return client.snapshot.bots.first(where: { $0.id == profile })?.name
            ?? (profile == "default" ? "Hermes" : profile)
    }

    private var replyTarget: WatchChatTarget {
        if let sessionKey = payload?.sessionKey, !sessionKey.isEmpty {
            return .session(profile: payload?.profile ?? target.profile, sessionKey: sessionKey)
        }
        return target
    }

    var body: some View {
        Group {
            if isLoading, payload == nil {
                ProgressView()
            } else if let error, payload == nil {
                VStack(spacing: 10) {
                    WatchStatusCard(
                        systemImage: error.code == .notSignedIn ? "person.crop.circle.badge.exclamationmark" : "exclamationmark.triangle.fill",
                        title: error.code == .notSignedIn ? "Not Signed In" : "Couldn’t Load Chat",
                        verbatimMessage: error.message
                    )
                    Button("Retry") {
                        Task { await load() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 6)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if let payload, !payload.messages.isEmpty {
                                ForEach(payload.messages) { message in
                                    messageRow(message)
                                        .id(message.id)
                                }
                            } else {
                                Text("No messages yet.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 16)
                            }

                            if payload?.isRunning == true {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .fixedSize()
                                    Text("Thinking…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 4)
                            }

                            Button {
                                onRecordReply(replyTarget)
                            } label: {
                                Label("Voice Reply", systemImage: "mic.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 8)
                            .id("watch-chat-bottom")
                        }
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: payload?.messages.last?.id) {
                        if let lastID = payload?.messages.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .navigationTitle(displayTitle)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .task(id: target) {
            await load()
        }
    }

    private func messageRow(_ message: WatchMessageItem) -> some View {
        let isUser = message.role == .user
        return VStack(alignment: isUser ? .trailing : .leading, spacing: 2) {
            Text(isUser ? String(localized: "You") : assistantLabel)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isUser ? Color.secondary : Color.accentColor)
            Text(message.text)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(
                    isUser ? Color.accentColor.opacity(0.24) : Color.secondary.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    private func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }
        let result = await client.fetchMessages(for: target)
        switch result {
        case .success(let messages):
            payload = messages
        case .failure(let failure):
            error = failure
        }
    }
}
