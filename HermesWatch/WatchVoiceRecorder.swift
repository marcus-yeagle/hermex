import AVFoundation
import Foundation
import Observation
import WatchKit

@MainActor
@Observable
final class WatchVoiceRecorder {
    enum State: Equatable {
        case idle
        case requestingPermission
        case recording
        case permissionDenied
    }

    struct RecordedClip: Sendable {
        let fileURL: URL
        let data: Data
        let duration: TimeInterval
    }

    enum FinishOutcome {
        case recorded(RecordedClip)
        case tooShort
        case failed(String)
        case none
    }

    static let recordingSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: 16_000.0,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 24_000,
        AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
    ]

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    private(set) var notice: String?

    @ObservationIgnored var onAutoFinish: (@MainActor (RecordedClip) -> Void)?
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var didActivateSession = false
    @ObservationIgnored private var isPressActive = false
    @ObservationIgnored private var startDate: Date?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?

    var isRecording: Bool { state == .recording }
    var isPermissionDenied: Bool { state == .permissionDenied }
    var progress: Double { min(1, max(0, elapsed / WatchRelayProtocol.maxVoiceDurationSeconds)) }

    init() {
        refreshPermissionStatus()
    }

    func refreshPermissionStatus() {
        switch AVAudioApplication.shared.recordPermission {
        case .denied:
            state = .permissionDenied
        case .granted, .undetermined:
            if state == .permissionDenied { state = .idle }
        @unknown default:
            break
        }
    }

    func beginHold() {
        guard state == .idle || state == .permissionDenied else { return }
        permissionTask?.cancel()
        permissionTask = nil
        isPressActive = true
        notice = nil
        elapsed = 0

        switch AVAudioApplication.shared.recordPermission {
        case .denied:
            isPressActive = false
            state = .permissionDenied
            return
        case .undetermined:
            state = .requestingPermission
            permissionTask = Task { @MainActor [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                guard let self, !Task.isCancelled, self.state == .requestingPermission else { return }
                self.permissionTask = nil
                guard granted else {
                    self.isPressActive = false
                    self.state = .permissionDenied
                    return
                }
                self.state = .idle
                guard self.isPressActive else { return }
                self.startRecordingNow()
            }
            return
        case .granted:
            startRecordingNow()
        @unknown default:
            startRecordingNow()
        }
    }

    private func startRecordingNow() {
        do {
            try startRecording()
            state = .recording
            startDate = Date()
            WKInterfaceDevice.current().play(.start)
            startTicker()
        } catch {
            isPressActive = false
            cancel(notice: String(localized: "Couldn’t start recording."))
        }
    }

    func endHold() -> FinishOutcome {
        isPressActive = false
        permissionTask?.cancel()
        permissionTask = nil
        if state == .requestingPermission {
            state = .idle
            return .none
        }
        guard state == .recording, let recorder, let fileURL else {
            cancel(notice: nil)
            return .none
        }

        let measured = max(recorder.currentTime, startDate.map { Date().timeIntervalSince($0) } ?? 0)
        stopRecorder()

        guard measured >= WatchRelayProtocol.minVoiceDurationSeconds else {
            discardFile()
            teardownSession()
            resetState()
            notice = String(localized: "Hold longer to record.")
            WKInterfaceDevice.current().play(.failure)
            return .tooShort
        }

        let data = try? Data(contentsOf: fileURL)
        teardownSession()
        resetState()

        guard let data, !data.isEmpty else {
            discardFile()
            let message = String(localized: "Couldn’t read the voice note.")
            notice = message
            WKInterfaceDevice.current().play(.failure)
            return .failed(message)
        }

        self.fileURL = nil
        WKInterfaceDevice.current().play(.stop)
        return .recorded(RecordedClip(fileURL: fileURL, data: data, duration: measured))
    }

    func cancel(notice: String?) {
        let wasRecording = state == .recording
        isPressActive = false
        permissionTask?.cancel()
        permissionTask = nil
        stopRecorder()
        discardFile()
        teardownSession()
        resetState()
        self.notice = notice
        if wasRecording {
            WKInterfaceDevice.current().play(.failure)
        }
    }

    func clearNotice() {
        notice = nil
    }

    private func startRecording() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [])
        try session.setActive(true)
        didActivateSession = true

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-voice-\(UUID().uuidString.prefix(8).lowercased()).m4a")
        let recorder = try AVAudioRecorder(url: url, settings: Self.recordingSettings)
        recorder.prepareToRecord()
        guard recorder.record() else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.recorder = recorder
        self.fileURL = url
    }

    private func stopRecorder() {
        if recorder?.isRecording == true {
            recorder?.stop()
        }
        recorder = nil
        startDate = nil
        stopTicker()
    }

    private func discardFile() {
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        fileURL = nil
    }

    private func teardownSession() {
        guard didActivateSession else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        didActivateSession = false
    }

    private func resetState() {
        state = AVAudioApplication.shared.recordPermission == .denied ? .permissionDenied : .idle
        elapsed = 0
    }

    private func startTicker() {
        stopTicker()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        guard state == .recording, let recorder, recorder.isRecording else { return }
        let current = max(recorder.currentTime, startDate.map { Date().timeIntervalSince($0) } ?? 0)
        elapsed = min(current, WatchRelayProtocol.maxVoiceDurationSeconds)
        if current >= WatchRelayProtocol.maxVoiceDurationSeconds {
            if case .recorded(let clip) = endHold() {
                onAutoFinish?(clip)
            }
        }
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }
}
