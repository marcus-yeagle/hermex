import SwiftUI

enum WatchRoute: Hashable {
    case record(WatchChatTarget)
    case chat(target: WatchChatTarget, title: String)
}

struct WatchHomeView: View {
    let client: WatchSessionClient
    @Binding var path: [WatchRoute]

    var body: some View {
        NavigationStack(path: $path) {
            List {
                statusBannerSection

                if client.snapshot.serverState == .ready {
                    Section {
                        Button {
                            path.append(.record(.newChat(profile: client.defaultProfile)))
                        } label: {
                            Label("Voice Note", systemImage: "mic.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .listRowPlatterColor(Color.accentColor.opacity(0.28))
                    }
                }

                if !client.snapshot.bots.isEmpty {
                    Section("Bots") {
                        ForEach(client.snapshot.bots) { bot in
                            NavigationLink(value: WatchRoute.chat(target: .botChat(profile: bot.id), title: bot.name)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(bot.name)
                                            .font(.body.weight(.medium))
                                            .lineLimit(1)
                                        if bot.pinned {
                                            Image(systemName: "pin.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let subtitle = bot.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                        }
                    }
                }

                if !client.snapshot.recentChats.isEmpty {
                    Section("Recent Chats") {
                        ForEach(client.snapshot.recentChats) { chat in
                            let title = chat.title.isEmpty ? String(localized: "Untitled Session") : chat.title
                            NavigationLink(value: WatchRoute.chat(
                                target: .session(profile: chat.profile, sessionKey: chat.sessionKey),
                                title: title
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(title)
                                        .font(.body.weight(.medium))
                                        .lineLimit(2)
                                    HStack(spacing: 6) {
                                        if let preview = chat.preview, !preview.isEmpty {
                                            Text(preview)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        } else if let date = chat.lastActiveAt {
                                            Text(date, style: .relative)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if client.snapshot.serverState == .ready, client.snapshot.bots.isEmpty {
                    Section {
                        Text("No chats yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(client.snapshot.serverTitle ?? "Hermex")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await client.refreshSnapshot() }
                    } label: {
                        if client.isRefreshingSnapshot {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(client.isRefreshingSnapshot)
                }
            }
            .navigationDestination(for: WatchRoute.self) { route in
                switch route {
                case .record(let target):
                    WatchRecordView(client: client, target: target) { destination in
                        let title = chatTitle(for: destination)
                        path.append(.chat(target: destination, title: title))
                    }
                case .chat(let target, let title):
                    WatchChatDetailView(client: client, target: target, initialTitle: title) { replyTarget in
                        path.append(.record(replyTarget))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var statusBannerSection: some View {
        switch client.statusIssue {
        case .none:
            EmptyView()
        case .phoneUnreachable:
            Section {
                WatchStatusCard(
                    systemImage: "iphone.slash",
                    title: "iPhone Unreachable",
                    message: "Bring your iPhone nearby to sync and send voice notes."
                )
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        case .notSignedIn:
            Section {
                WatchStatusCard(
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    title: "Not Signed In",
                    message: "Sign in to a Hermes server in Hermex on iPhone."
                )
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        case .unsupportedServer:
            Section {
                WatchStatusCard(
                    systemImage: "server.rack",
                    title: "Hermes Server Required",
                    message: "Switch to a Hermes server in Hermex on iPhone."
                )
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        case .serverError(let message):
            Section {
                VStack(spacing: 8) {
                    WatchStatusCard(
                        systemImage: "exclamationmark.triangle.fill",
                        title: "Server Error",
                        verbatimMessage: message
                    )
                    Button("Retry") {
                        Task { await client.refreshSnapshot() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    private func chatTitle(for target: WatchChatTarget) -> String {
        switch target {
        case .newChat(let profile):
            return client.snapshot.bots.first(where: { $0.id == profile })?.name ?? String(localized: "New Chat")
        case .botChat(let profile):
            return client.snapshot.bots.first(where: { $0.id == profile })?.name ?? profile
        case .session(let profile, let sessionKey):
            return client.snapshot.recentChats.first(where: { $0.profile == profile && $0.sessionKey == sessionKey })?.title
                ?? String(localized: "Untitled Session")
        }
    }
}
