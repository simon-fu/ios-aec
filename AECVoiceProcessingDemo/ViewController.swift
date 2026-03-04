import AVFoundation
import UIKit

final class ViewController: UIViewController {
    private var useVoiceProcessingIO = true
    private var useSpeakerOutput = true
    private var useMicrophoneInput = false
    private var useWavFileSource = true

    private var audioEngine: AudioLoopEngine?

    private let toggleButton = UIButton(type: .system)
    private let unitTypeLabel = UILabel()
    private let unitTypeSwitch = UISwitch()
    private let outputRouteLabel = UILabel()
    private let outputRouteSwitch = UISwitch()
    private let micCaptureLabel = UILabel()
    private let micCaptureSwitch = UISwitch()
    private let playbackSourceLabel = UILabel()
    private let playbackSourceSwitch = UISwitch()
    private let controlsStack = UIStackView()
    private let logTextView = UITextView()

    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "AEC Volume Demo"
        view.backgroundColor = .systemBackground

        setupUI()
        registerNotifications()
        updateButtonState()
        refreshSwitchLabels()

        appendLog("Ready. AudioUnit=\(currentAudioUnitTypeName()), output=\(currentOutputRouteName()), mic=\(currentMicCaptureName()), source=\(currentPlaybackSourceName())")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        audioEngine?.stop()
    }

    @objc
    private func didTapToggle() {
        started ? stopAudio() : startAudio()
    }

    @objc
    private func didChangeUnitTypeSwitch(_ sender: UISwitch) {
        guard !started else {
            sender.setOn(useVoiceProcessingIO, animated: true)
            appendLog("AudioUnit type can only change before Start")
            return
        }
        useVoiceProcessingIO = sender.isOn
        refreshSwitchLabels()
        appendLog("AudioUnit switched to \(currentAudioUnitTypeName())")
    }

    @objc
    private func didChangeOutputRouteSwitch(_ sender: UISwitch) {
        useSpeakerOutput = sender.isOn
        refreshSwitchLabels()
        appendLog("Output preference switched to \(currentOutputRouteName())")
        if started {
            audioEngine?.updateOutputRoute(useSpeakerOutput: useSpeakerOutput)
        }
    }

    @objc
    private func didChangeMicCaptureSwitch(_ sender: UISwitch) {
        guard !started else {
            sender.setOn(useMicrophoneInput, animated: true)
            appendLog("Microphone capture can only change before Start")
            return
        }
        useMicrophoneInput = sender.isOn
        refreshSwitchLabels()
        appendLog("Microphone capture switched to \(currentMicCaptureName())")
    }

    @objc
    private func didChangePlaybackSourceSwitch(_ sender: UISwitch) {
        guard !started else {
            sender.setOn(useWavFileSource, animated: true)
            appendLog("Playback source can only change before Start")
            return
        }
        useWavFileSource = sender.isOn
        refreshSwitchLabels()
        appendLog("Playback source switched to \(currentPlaybackSourceName())")
    }

    @objc
    private func handleRouteChanged(_ notification: Notification) {
        var reasonDescription = "unknown"
        if let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
           let reason = AVAudioSession.RouteChangeReason(rawValue: raw) {
            reasonDescription = "\(reason.rawValue)"
        }
        appendLog("Route changed. reason=\(reasonDescription)")
        audioEngine?.logSessionAndRouteSnapshot(prefix: "Route change")
    }

    private func startAudio() {
        if !useMicrophoneInput {
            appendLog("Mic capture is Off, skip microphone permission request")
            runStartSequence()
            return
        }

        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            runStartSequence()
        case .undetermined:
            appendLog("Requesting microphone permission...")
            session.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else {
                        return
                    }
                    if granted {
                        self.runStartSequence()
                    } else {
                        self.appendLog("Microphone permission denied")
                    }
                }
            }
        case .denied:
            appendLog("Microphone permission denied. Enable it in Settings.")
        @unknown default:
            runStartSequence()
        }
    }

    private func runStartSequence() {
        do {
            appendLog("Starting with AudioUnit=\(currentAudioUnitTypeName()), output=\(currentOutputRouteName()), mic=\(currentMicCaptureName()), source=\(currentPlaybackSourceName())")
            audioEngine?.stop()
            let engine = AudioLoopEngine(
                config: makeCurrentConfig(),
                logHandler: { [weak self] message in
                    self?.appendLog(message)
                }
            )
            try engine.start()
            audioEngine = engine
            started = true
            updateButtonState()
        } catch {
            appendLog("Start failed: \(error.localizedDescription)")
            started = false
            updateButtonState()
        }
    }

    private func stopAudio(logMessage: Bool = true) {
        audioEngine?.stop()
        audioEngine = nil
        started = false
        updateButtonState()
        if logMessage {
            appendLog("Stopped")
        }
    }

    private func setupUI() {
        toggleButton.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        logTextView.translatesAutoresizingMaskIntoConstraints = false

        toggleButton.configuration = .filled()
        toggleButton.configuration?.title = "Start"
        toggleButton.configuration?.cornerStyle = .large
        toggleButton.addTarget(self, action: #selector(didTapToggle), for: .touchUpInside)

        unitTypeSwitch.isOn = useVoiceProcessingIO
        unitTypeSwitch.addTarget(self, action: #selector(didChangeUnitTypeSwitch(_:)), for: .valueChanged)
        outputRouteSwitch.isOn = useSpeakerOutput
        outputRouteSwitch.addTarget(self, action: #selector(didChangeOutputRouteSwitch(_:)), for: .valueChanged)
        micCaptureSwitch.isOn = useMicrophoneInput
        micCaptureSwitch.addTarget(self, action: #selector(didChangeMicCaptureSwitch(_:)), for: .valueChanged)
        playbackSourceSwitch.isOn = useWavFileSource
        playbackSourceSwitch.addTarget(self, action: #selector(didChangePlaybackSourceSwitch(_:)), for: .valueChanged)

        unitTypeLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        outputRouteLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        micCaptureLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        playbackSourceLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)

        controlsStack.axis = .vertical
        controlsStack.spacing = 8
        controlsStack.addArrangedSubview(makeSwitchRow(label: unitTypeLabel, switchControl: unitTypeSwitch))
        controlsStack.addArrangedSubview(makeSwitchRow(label: outputRouteLabel, switchControl: outputRouteSwitch))
        controlsStack.addArrangedSubview(makeSwitchRow(label: micCaptureLabel, switchControl: micCaptureSwitch))
        controlsStack.addArrangedSubview(makeSwitchRow(label: playbackSourceLabel, switchControl: playbackSourceSwitch))

        logTextView.isEditable = false
        logTextView.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        logTextView.backgroundColor = UIColor.secondarySystemBackground
        logTextView.layer.cornerRadius = 10

        view.addSubview(toggleButton)
        view.addSubview(controlsStack)
        view.addSubview(logTextView)

        NSLayoutConstraint.activate([
            toggleButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            toggleButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            toggleButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            toggleButton.heightAnchor.constraint(equalToConstant: 48),

            controlsStack.topAnchor.constraint(equalTo: toggleButton.bottomAnchor, constant: 12),
            controlsStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            controlsStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),

            logTextView.topAnchor.constraint(equalTo: controlsStack.bottomAnchor, constant: 12),
            logTextView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            logTextView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            logTextView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16)
        ])
    }

    private func registerNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChanged(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    private func updateButtonState() {
        toggleButton.configuration?.title = started ? "Stop" : "Start"
        unitTypeSwitch.isEnabled = !started
        micCaptureSwitch.isEnabled = !started
        playbackSourceSwitch.isEnabled = !started
        unitTypeLabel.alpha = started ? 0.5 : 1.0
        micCaptureLabel.alpha = started ? 0.5 : 1.0
        playbackSourceLabel.alpha = started ? 0.5 : 1.0
    }

    private func refreshSwitchLabels() {
        unitTypeLabel.text = "AudioUnit: \(currentAudioUnitTypeName())"
        outputRouteLabel.text = "Output: \(currentOutputRouteName())"
        micCaptureLabel.text = "Mic: \(currentMicCaptureName())"
        playbackSourceLabel.text = "Source: \(currentPlaybackSourceName())"
    }

    private func currentAudioUnitTypeName() -> String {
        useVoiceProcessingIO ? "VoiceProcessingIO" : "RemoteIO"
    }

    private func currentOutputRouteName() -> String {
        useSpeakerOutput ? "Speaker" : "Receiver"
    }

    private func currentMicCaptureName() -> String {
        useMicrophoneInput ? "On" : "Off"
    }

    private func currentPlaybackSourceName() -> String {
        useWavFileSource ? "WAV (bundle/news.wav)" : "440Hz Sine"
    }

    private func makeCurrentConfig() -> AudioLoopEngine.Config {
        .init(
            useVoiceProcessingIO: useVoiceProcessingIO,
            useSpeakerOutput: useSpeakerOutput,
            useMicrophoneInput: useMicrophoneInput,
            useWavFileSource: useWavFileSource,
            toneFrequency: 440,
            toneAmplitude: 0.2,
            preferredSampleRate: 48_000
        )
    }

    private func makeSwitchRow(label: UILabel, switchControl: UISwitch) -> UIStackView {
        let spacer = UIView()
        let row = UIStackView(arrangedSubviews: [label, spacer, switchControl])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        return row
    }

    private func appendLog(_ message: String) {
        let timestamp = Self.timestampFormatter.string(from: Date())
        let line = "[\(timestamp)] \(message)"
        print(line)

        DispatchQueue.main.async {
            let original = self.logTextView.text ?? ""
            let updated = original.isEmpty ? line : "\(original)\n\(line)"
            self.logTextView.text = updated

            let range = NSRange(location: max(updated.count - 1, 0), length: 1)
            self.logTextView.scrollRangeToVisible(range)
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}
