import SwiftUI

struct WatchRecordView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let client: WatchSessionClient
    @State var target: WatchChatTarget
    let onOpenChat: (WatchChatTarget) -> Void

    @State private var recorder = WatchVoiceRecorder()
    @State private var isHolding = false
    @GestureState private var isPressing = false
    @State private var isShowingTargetPicker = false

    private var botName: String {
        client.snapshot.bots.first(where: { $0.id == target.profile })?.name
            ?? (target.profile == "default" ? "Hermes" : target.profile)
    }

    private var targetSubtitle: String {
        switch target {
        case .newChat:
            return String(localized: "New Chat")
        case .botChat:
            return String(localized: "Bot Chat")
        case .session(_, let key):
            if let title = client.snapshot.recentChats.first(where: { $0.sessionKey == key && $0.profile == target.profile })?.title,
               !title.isEmpty {
                return title
            }
            return String(localized: "Active Chat")
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    targetChip

                    if recorder.isPermissionDenied {
                        micDeniedCard
                    } else if hasBlockingIssue {
                        blockedIssueCard
                    } else {
                        holdButtonSection
                    }

                    if let notice = recorder.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if let error = client.turnError {
                        turnErrorCard(error)
                            .id("watch-turn-result")
                    }

                    if let turn = client.activeTurn {
                        turnCard(turn)
                            .id("watch-turn-result")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }
            .onChange(of: client.activeTurn?.phase) { _, phase in
                guard phase != nil else { return }
                scrollToResult(proxy)
            }
            .onChange(of: client.activeTurn?.replyText) { _, reply in
                guard reply != nil else { return }
                scrollToResult(proxy)
            }
            .onChange(of: client.turnError) { _, error in
                guard error != nil else { return }
                scrollToResult(proxy)
            }
        }
        .navigationTitle("Voice Note")
        .sheet(isPresented: $isShowingTargetPicker) {
            WatchTargetPickerView(
                bots: client.snapshot.bots,
                recentChats: client.snapshot.recentChats,
                selected: $target
            )
        }
        .onAppear {
            recorder.refreshPermissionStatus()
            recorder.onAutoFinish = { clip in
                isHolding = false
                send(clip)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, recorder.isRecording || isHolding {
                isHolding = false
                recorder.cancel(notice: String(localized: "Recording cancelled."))
            }
        }
        .onChange(of: isLuminanceReduced) { _, dimmed in
            if dimmed, recorder.isRecording || isHolding {
                isHolding = false
                recorder.cancel(notice: String(localized: "Recording cancelled."))
            }
        }
        .onChange(of: isPressing) { _, pressing in
            if !pressing, isHolding {
                isHolding = false
                recorder.cancel(notice: String(localized: "Recording cancelled."))
            }
        }
        .onDisappear {
            if recorder.isRecording || isHolding {
                isHolding = false
                recorder.cancel(notice: nil)
            }
        }
    }

    private var targetChip: some View {
        Button {
            isShowingTargetPicker = true
        } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(botName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(targetSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(recorder.isRecording)
    }

    private var hasBlockingIssue: Bool {
        switch client.statusIssue {
        case .phoneUnreachable, .notSignedIn, .unsupportedServer: return true
        case .none, .serverError: return false
        }
    }

    @ViewBuilder
    private var blockedIssueCard: some View {
        switch client.statusIssue {
        case .phoneUnreachable:
            WatchStatusCard(
                systemImage: "iphone.slash",
                title: "iPhone Unreachable",
                message: "Bring your iPhone nearby to sync and send voice notes."
            )
        case .notSignedIn:
            WatchStatusCard(
                systemImage: "person.crop.circle.badge.exclamationmark",
                title: "Not Signed In",
                message: "Sign in to a Hermes server in Hermex on iPhone."
            )
        case .unsupportedServer:
            WatchStatusCard(
                systemImage: "server.rack",
                title: "Hermes Server Required",
                message: "Switch to a Hermes server in Hermex on iPhone."
            )
        case .none, .serverError:
            EmptyView()
        }
    }

    private var micDeniedCard: some View {
        WatchStatusCard(
            systemImage: "mic.slash.fill",
            title: "Microphone Denied",
            message: "Allow Microphone for Hermex in Watch Settings."
        )
    }

    private var holdButtonSection: some View {
        let isBusy = client.activeTurn.map { !$0.phase.isTerminal } == true
        return VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 5)
                    .frame(width: 82, height: 82)
                if recorder.isRecording {
                    Circle()
                        .trim(from: 0, to: recorder.progress)
                        .stroke(Color.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 82, height: 82)
                }
                Circle()
                    .fill(recorder.isRecording ? Color.red : Color.accentColor)
                    .frame(width: 70, height: 70)
                    .scaleEffect(recorder.isRecording && !reduceMotion ? 1.06 : 1.0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: recorder.isRecording)
                Image(systemName: recorder.isRecording ? "waveform" : "mic.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .contentShape(Circle())
            .opacity(isBusy ? 0.45 : 1)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { _, state, _ in
                        state = true
                    }
                    .onChanged { _ in
                        guard !isBusy, !isHolding else { return }
                        isHolding = true
                        recorder.beginHold()
                    }
                    .onEnded { _ in
                        guard isHolding else { return }
                        isHolding = false
                        if case .recorded(let clip) = recorder.endHold() {
                            send(clip)
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(recorder.isRecording ? Text("Recording voice note") : Text("Hold to Talk"))
            .accessibilityHint(Text("Press and hold to record up to 60 seconds."))

            if recorder.isRecording {
                Text(formattedDuration(recorder.elapsed) + " / 1:00")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.red)
            } else {
                Text("Hold to Talk")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func turnCard(_ turn: WatchTurnStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if turn.phase == .waitingForInput {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                } else if !turn.phase.isTerminal {
                    ProgressView()
                        .controlSize(.mini)
                        .fixedSize()
                } else {
                    Image(systemName: turn.phase == .completed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(turn.phase == .completed ? .green : .orange)
                }
                Text(phaseLabel(turn.phase))
                    .font(.caption.weight(.semibold))
            }

            if let transcript = turn.transcript, !transcript.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("You")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(transcript)
                        .font(.footnote)
                }
            }

            if let reply = turn.replyText, !reply.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    Text(botName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(reply)
                        .font(.body)
                }
            }

            if let key = turn.sessionKey, !key.isEmpty, turn.phase == .completed || turn.phase == .waitingForInput {
                Button("Open Chat") {
                    onOpenChat(.session(profile: turn.profile, sessionKey: key))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func turnErrorCard(_ error: WatchRelayErrorPayload) -> some View {
        WatchStatusCard(
            systemImage: error.code == .notSignedIn ? "person.crop.circle.badge.exclamationmark" : "exclamationmark.triangle.fill",
            title: error.code == .emptyTranscript ? "No Speech Heard" : "Server Error",
            verbatimMessage: error.message
        )
    }

    private func scrollToResult(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo("watch-turn-result", anchor: .top)
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo("watch-turn-result", anchor: .top)
            }
        }
    }

    private func send(_ clip: WatchVoiceRecorder.RecordedClip) {
        recorder.clearNotice()
        let destination = target
        Task {
            await client.sendVoiceNote(clip: clip, target: destination)
            if let key = client.activeTurn?.sessionKey, !key.isEmpty, case .newChat(let profile) = target {
                target = .session(profile: profile, sessionKey: key)
            }
        }
    }

    private func phaseLabel(_ phase: WatchTurnPhase) -> LocalizedStringKey {
        switch phase {
        case .transcribing: "Transcribing…"
        case .sending: "Sending…"
        case .thinking: "Thinking…"
        case .waitingForInput: "Needs approval on iPhone"
        case .completed: "Reply"
        case .failed: "Failed"
        case .unknown: "Working…"
        }
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct WatchTargetPickerView: View {
    @Environment(\.dismiss) private var dismiss

    let bots: [WatchBotSummary]
    let recentChats: [WatchChatSummary]
    @Binding var selected: WatchChatTarget

    @State private var chosenProfile: String = "default"

    private var availableBots: [WatchBotSummary] {
        if !bots.isEmpty { return bots }
        return [WatchBotSummary(id: "default", name: "Hermes")]
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Destination") {
                    Button {
                        selected = .newChat(profile: chosenProfile)
                        dismiss()
                    } label: {
                        HStack {
                            Label("New Chat", systemImage: "square.and.pencil")
                            Spacer()
                            if case .newChat(let profile) = selected, profile == chosenProfile {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }

                    Button {
                        selected = .botChat(profile: chosenProfile)
                        dismiss()
                    } label: {
                        HStack {
                            Label("Bot Chat", systemImage: "bubble.left.and.bubble.right")
                            Spacer()
                            if case .botChat(let profile) = selected, profile == chosenProfile {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                Section("Bots") {
                    ForEach(availableBots) { bot in
                        Button {
                            chosenProfile = bot.id
                            switch selected {
                            case .newChat:
                                selected = .newChat(profile: bot.id)
                            case .botChat, .session:
                                selected = .botChat(profile: bot.id)
                            }
                        } label: {
                            HStack {
                                Text(bot.name)
                                    .lineLimit(1)
                                Spacer()
                                if chosenProfile == bot.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }

                let matchingChats = recentChats.filter { $0.profile == chosenProfile }
                if !matchingChats.isEmpty {
                    Section("Recent Chats") {
                        ForEach(matchingChats.prefix(8)) { chat in
                            Button {
                                selected = .session(profile: chat.profile, sessionKey: chat.sessionKey)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(chat.title.isEmpty ? String(localized: "Untitled Session") : chat.title)
                                        .lineLimit(2)
                                    Spacer()
                                    if case .session(let profile, let key) = selected,
                                       profile == chat.profile, key == chat.sessionKey {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Send To")
            .onAppear {
                chosenProfile = selected.profile
            }
        }
    }
}

struct WatchStatusCard: View {
    let systemImage: String
    let title: LocalizedStringKey
    let messageText: Text

    init(systemImage: String, title: LocalizedStringKey, message: LocalizedStringKey) {
        self.systemImage = systemImage
        self.title = title
        self.messageText = Text(message)
    }

    init(systemImage: String, title: LocalizedStringKey, verbatimMessage: String) {
        self.systemImage = systemImage
        self.title = title
        self.messageText = Text(verbatimMessage)
    }

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.orange)
            Text(title)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
            messageText
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
