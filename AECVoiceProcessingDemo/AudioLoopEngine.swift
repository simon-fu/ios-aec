import AVFoundation
import AudioToolbox

final class AudioLoopEngine {
    struct Config {
        var useVoiceProcessingIO: Bool
        var useSpeakerOutput: Bool
        var useMicrophoneInput: Bool
        var useWavFileSource: Bool
        var toneFrequency: Float
        var toneAmplitude: Float
        var preferredSampleRate: Double

        static let `default` = Config(
            useVoiceProcessingIO: true,
            useSpeakerOutput: true,
            useMicrophoneInput: false,
            useWavFileSource: true,
            toneFrequency: 440,
            toneAmplitude: 0.2,
            preferredSampleRate: 48_000
        )
    }

    typealias LogHandler = (String) -> Void

    private enum EngineError: LocalizedError {
        case componentNotFound
        case osStatus(operation: String, status: OSStatus)
        case invalidWavFile(String)
        case wavLoadFailed(path: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .componentNotFound:
                return "AudioComponentFindNext failed: component not found"
            case let .osStatus(operation, status):
                return "\(operation) failed with OSStatus=\(status) (\(Self.fourCCString(status)))"
            case let .invalidWavFile(message):
                return "Invalid wav file: \(message)"
            case let .wavLoadFailed(path, reason):
                return "Failed to load wav file \(path): \(reason)"
            }
        }

        private static func fourCCString(_ status: OSStatus) -> String {
            let value = UInt32(bitPattern: status)
            let bytes: [UInt8] = [
                UInt8((value >> 24) & 0xFF),
                UInt8((value >> 16) & 0xFF),
                UInt8((value >> 8) & 0xFF),
                UInt8(value & 0xFF)
            ]

            guard bytes.allSatisfy({ (32...126).contains($0) }) else {
                return "not-fourcc"
            }
            return String(bytes: bytes, encoding: .ascii) ?? "not-fourcc"
        }
    }

    private static let twoPi: Float = .pi * 2

    private let config: Config
    private let logHandler: LogHandler

    private var audioUnit: AudioUnit?
    private var phase: Float = 0
    private var phaseIncrement: Float = 0
    private var inputScratch: [Float] = Array(repeating: 0, count: 4096)
    private var playbackSamples: [Float] = []
    private var playbackReadIndex = 0

    private(set) var isRunning = false

    init(config: Config = .default, logHandler: @escaping LogHandler) {
        self.config = config
        self.logHandler = logHandler
    }

    deinit {
        stop()
    }

    func start() throws {
        guard !isRunning else {
            log("Engine already running")
            return
        }

        do {
            let actualSampleRate = try configureSession()
            phase = 0
            phaseIncrement = Self.twoPi * config.toneFrequency / Float(actualSampleRate)
            try preparePlaybackSource(outputSampleRate: actualSampleRate)

            let subtype = config.useVoiceProcessingIO
                ? kAudioUnitSubType_VoiceProcessingIO
                : kAudioUnitSubType_RemoteIO
            log("Using AudioUnit subtype: \(subtypeName(subtype))")
            log("Microphone capture: \(config.useMicrophoneInput ? "enabled" : "disabled")")

            try setupAudioUnit(subtype: subtype, sampleRate: actualSampleRate)
            isRunning = true
            logSessionAndRouteSnapshot(prefix: "Start completed")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let unit = audioUnit {
            let stopStatus = AudioOutputUnitStop(unit)
            if stopStatus != noErr {
                log("AudioOutputUnitStop status=\(stopStatus)")
            }

            let uninitStatus = AudioUnitUninitialize(unit)
            if uninitStatus != noErr {
                log("AudioUnitUninitialize status=\(uninitStatus)")
            }

            let disposeStatus = AudioComponentInstanceDispose(unit)
            if disposeStatus != noErr {
                log("AudioComponentInstanceDispose status=\(disposeStatus)")
            }
        }

        audioUnit = nil
        isRunning = false
        playbackSamples.removeAll(keepingCapacity: false)
        playbackReadIndex = 0

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: [.notifyOthersOnDeactivation])
            log("Session deactivated")
        } catch {
            log("setActive(false) failed: \(error.localizedDescription)")
        }
    }

    func logSessionAndRouteSnapshot(prefix: String = "Snapshot") {
        let session = AVAudioSession.sharedInstance()

        let inputs = session.currentRoute.inputs
            .map { "\($0.portType.rawValue)(\($0.portName))" }
            .joined(separator: ", ")
        let outputs = session.currentRoute.outputs
            .map { "\($0.portType.rawValue)(\($0.portName))" }
            .joined(separator: ", ")
        let speakerSelected = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }

        log("[\(prefix)] Route inputs: [\(inputs)]")
        log("[\(prefix)] Route outputs: [\(outputs)] | builtInSpeaker=\(speakerSelected)")
        log("[\(prefix)] category=\(session.category.rawValue), mode=\(session.mode.rawValue), options=\(categoryOptionsString(session.categoryOptions))")
        log("[\(prefix)] sampleRate=\(session.sampleRate), ioBufferDuration=\(session.ioBufferDuration)")
    }

    func updateOutputRoute(useSpeakerOutput: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: makeCategoryOptions(useSpeakerOutput: useSpeakerOutput)
            )
            try session.overrideOutputAudioPort(useSpeakerOutput ? .speaker : .none)
            log("Live output route preference set to \(useSpeakerOutput ? "Speaker" : "Receiver")")
            logSessionAndRouteSnapshot(prefix: "Live route update")
        } catch {
            log("Live output route update failed: \(error.localizedDescription)")
        }
    }

    private func configureSession() throws -> Double {
        let session = AVAudioSession.sharedInstance()

        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: makeCategoryOptions(useSpeakerOutput: config.useSpeakerOutput)
        )
        try session.setPreferredSampleRate(config.preferredSampleRate)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        try session.overrideOutputAudioPort(config.useSpeakerOutput ? .speaker : .none)

        return session.sampleRate
    }

    private func setupAudioUnit(subtype: OSType, sampleRate: Double) throws {
        var componentDescription = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: subtype,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &componentDescription) else {
            throw EngineError.componentNotFound
        }

        var instance: AudioUnit?
        try checkStatus(AudioComponentInstanceNew(component, &instance), operation: "AudioComponentInstanceNew")

        guard let unit = instance else {
            throw EngineError.componentNotFound
        }

        audioUnit = unit

        var enableOutputIO: UInt32 = 1
        try checkStatus(
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &enableOutputIO,
                UInt32(MemoryLayout<UInt32>.size)
            ),
            operation: "Enable output bus 0"
        )

        var enableInputIO: UInt32 = config.useMicrophoneInput ? 1 : 0
        try checkStatus(
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &enableInputIO,
                UInt32(MemoryLayout<UInt32>.size)
            ),
            operation: "Enable input bus 1"
        )

        var streamFormat = makeAudioStreamDescription(sampleRate: sampleRate)
        try checkStatus(
            AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &streamFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            ),
            operation: "Set output stream format"
        )

        if config.useMicrophoneInput {
            try checkStatus(
                AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Output,
                    1,
                    &streamFormat,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                operation: "Set input stream format"
            )
        }

        var outputCallback = AURenderCallbackStruct(
            inputProc: Self.outputRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try checkStatus(
            AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &outputCallback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ),
            operation: "Set output render callback"
        )

        if config.useMicrophoneInput {
            var inputCallback = AURenderCallbackStruct(
                inputProc: Self.inputRenderCallback,
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            try checkStatus(
                AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    1,
                    &inputCallback,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                ),
                operation: "Set input callback"
            )
        }

        if subtype == kAudioUnitSubType_VoiceProcessingIO {
            var bypassVoiceProcessing: UInt32 = 0
            let status = AudioUnitSetProperty(
                unit,
                kAUVoiceIOProperty_BypassVoiceProcessing,
                kAudioUnitScope_Global,
                0,
                &bypassVoiceProcessing,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status == noErr {
                log("Voice processing active (bypass=0)")
            } else {
                log("Failed to force voice processing status=\(status)")
            }
        }

        try checkStatus(AudioUnitInitialize(unit), operation: "AudioUnitInitialize")
        try checkStatus(AudioOutputUnitStart(unit), operation: "AudioOutputUnitStart")
    }

    private func renderTone(ioData: UnsafeMutablePointer<AudioBufferList>?, numberFrames: UInt32) -> OSStatus {
        guard let ioData else {
            return noErr
        }

        let hasWavSource = !playbackSamples.isEmpty
        var localPhase = phase
        let phaseStep = phaseIncrement
        var localReadIndex = playbackReadIndex
        let bufferList = UnsafeMutableAudioBufferListPointer(ioData)

        for frame in 0 ..< Int(numberFrames) {
            let sample: Float
            if hasWavSource {
                sample = playbackSamples[localReadIndex]
                localReadIndex += 1
                if localReadIndex >= playbackSamples.count {
                    localReadIndex = 0
                }
            } else {
                sample = sinf(localPhase) * config.toneAmplitude
                localPhase += phaseStep
                if localPhase >= Self.twoPi {
                    localPhase -= Self.twoPi
                }
            }

            for buffer in bufferList {
                guard let mData = buffer.mData else {
                    continue
                }
                mData.assumingMemoryBound(to: Float.self)[frame] = sample
            }
        }

        phase = localPhase
        playbackReadIndex = localReadIndex
        return noErr
    }

    private func pullInput(
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        numberFrames: UInt32
    ) -> OSStatus {
        guard let unit = audioUnit else {
            return noErr
        }

        let frameCount = Int(numberFrames)
        guard frameCount <= inputScratch.count else {
            return kAudio_ParamError
        }

        return inputScratch.withUnsafeMutableBytes { rawBuffer in
            let audioBuffer = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(frameCount * MemoryLayout<Float>.size),
                mData: rawBuffer.baseAddress
            )
            var bufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: audioBuffer)
            return AudioUnitRender(unit, actionFlags, timeStamp, 1, numberFrames, &bufferList)
        }
    }

    private static let outputRenderCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
        let engine = Unmanaged<AudioLoopEngine>.fromOpaque(inRefCon).takeUnretainedValue()
        return engine.renderTone(ioData: ioData, numberFrames: inNumberFrames)
    }

    private static let inputRenderCallback: AURenderCallback = { inRefCon, ioActionFlags, inTimeStamp, _, inNumberFrames, _ in
        let engine = Unmanaged<AudioLoopEngine>.fromOpaque(inRefCon).takeUnretainedValue()
        return engine.pullInput(actionFlags: ioActionFlags, timeStamp: inTimeStamp, numberFrames: inNumberFrames)
    }

    private func makeAudioStreamDescription(sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private func makeCategoryOptions(useSpeakerOutput: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
        if useSpeakerOutput {
            options.insert(.defaultToSpeaker)
        }
        return options
    }

    private func preparePlaybackSource(outputSampleRate: Double) throws {
        playbackReadIndex = 0

        if !config.useWavFileSource {
            playbackSamples.removeAll(keepingCapacity: true)
            log("Playback source: 440Hz sine")
            return
        }

        guard let bundledURL = Bundle.main.url(forResource: "news", withExtension: "wav") else {
            throw EngineError.wavLoadFailed(
                path: "Bundle.main/news.wav",
                reason: "not found in app bundle (build from host news.wav first)"
            )
        }
        let path = bundledURL.path
        do {
            let result = try loadPCM16WavFile(path: path, targetSampleRate: outputSampleRate)
            playbackSamples = result.samples
            guard !playbackSamples.isEmpty else {
                throw EngineError.invalidWavFile("data chunk has no samples")
            }
            let sourceRateString = String(format: "%.1f", result.sourceSampleRate)
            let outputRateString = String(format: "%.1f", outputSampleRate)
            log("Playback source: bundle/news.wav, srcSR=\(sourceRateString), outSR=\(outputRateString), srcCh=\(result.channels), samples=\(playbackSamples.count)")
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.wavLoadFailed(path: path, reason: error.localizedDescription)
        }
    }

    private func loadPCM16WavFile(path: String, targetSampleRate: Double) throws -> (samples: [Float], sourceSampleRate: Double, channels: Int) {
        let url = URL(fileURLWithPath: path)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EngineError.wavLoadFailed(path: path, reason: "file not found or unreadable")
        }

        guard data.count >= 44 else {
            throw EngineError.invalidWavFile("file too small")
        }
        guard stringAt(data, offset: 0, length: 4) == "RIFF",
              stringAt(data, offset: 8, length: 4) == "WAVE" else {
            throw EngineError.invalidWavFile("missing RIFF/WAVE header")
        }

        var formatChunkOffset: Int?
        var formatChunkSize: Int = 0
        var dataChunkOffset: Int?
        var dataChunkSize: Int = 0
        var offset = 12

        while offset + 8 <= data.count {
            let chunkID = stringAt(data, offset: offset, length: 4)
            let chunkSize = Int(readUInt32LE(data, offset: offset + 4))
            let chunkDataOffset = offset + 8
            let chunkEnd = chunkDataOffset + chunkSize
            guard chunkEnd <= data.count else {
                throw EngineError.invalidWavFile("chunk \(chunkID) exceeds file size")
            }

            if chunkID == "fmt " {
                formatChunkOffset = chunkDataOffset
                formatChunkSize = chunkSize
            } else if chunkID == "data" {
                dataChunkOffset = chunkDataOffset
                dataChunkSize = chunkSize
            }

            let paddedChunkSize = chunkSize + (chunkSize % 2)
            offset = chunkDataOffset + paddedChunkSize
        }

        guard let fmtOffset = formatChunkOffset, formatChunkSize >= 16 else {
            throw EngineError.invalidWavFile("missing fmt chunk")
        }
        guard let pcmDataOffset = dataChunkOffset, dataChunkSize > 0 else {
            throw EngineError.invalidWavFile("missing data chunk")
        }

        let audioFormat = readUInt16LE(data, offset: fmtOffset)
        let channels = Int(readUInt16LE(data, offset: fmtOffset + 2))
        let sourceSampleRate = Double(readUInt32LE(data, offset: fmtOffset + 4))
        let blockAlign = Int(readUInt16LE(data, offset: fmtOffset + 12))
        let bitsPerSample = Int(readUInt16LE(data, offset: fmtOffset + 14))

        guard audioFormat == 1 else {
            throw EngineError.invalidWavFile("only PCM format (1) is supported")
        }
        guard channels > 0 else {
            throw EngineError.invalidWavFile("invalid channel count")
        }
        guard bitsPerSample == 16 else {
            throw EngineError.invalidWavFile("only 16-bit PCM is supported")
        }
        guard blockAlign == channels * 2 else {
            throw EngineError.invalidWavFile("invalid blockAlign for 16-bit PCM")
        }
        guard sourceSampleRate > 0, targetSampleRate > 0 else {
            throw EngineError.invalidWavFile("invalid sample rate")
        }

        let frameCount = dataChunkSize / blockAlign
        guard frameCount > 0 else {
            throw EngineError.invalidWavFile("no PCM frames in data chunk")
        }

        var mono = [Float]()
        mono.reserveCapacity(frameCount)
        var cursor = pcmDataOffset
        for _ in 0 ..< frameCount {
            var acc: Float = 0
            for _ in 0 ..< channels {
                guard cursor + 1 < data.count else {
                    throw EngineError.invalidWavFile("unexpected end of pcm data")
                }
                let word = UInt16(data[cursor]) | (UInt16(data[cursor + 1]) << 8)
                let sample = Int16(bitPattern: word)
                acc += Float(sample) / 32768.0
                cursor += 2
            }
            mono.append(acc / Float(channels))
        }

        let output: [Float]
        if abs(sourceSampleRate - targetSampleRate) < 0.5 {
            output = mono
        } else {
            output = resampleLinear(input: mono, sourceRate: sourceSampleRate, targetRate: targetSampleRate)
        }

        return (output, sourceSampleRate, channels)
    }

    private func resampleLinear(input: [Float], sourceRate: Double, targetRate: Double) -> [Float] {
        guard input.count > 1 else {
            return input
        }

        let outCount = max(1, Int((Double(input.count) * targetRate / sourceRate).rounded()))
        var output = [Float]()
        output.reserveCapacity(outCount)

        for index in 0 ..< outCount {
            let srcPos = Double(index) * sourceRate / targetRate
            let srcIndex = Int(srcPos)
            let frac = Float(srcPos - Double(srcIndex))

            if srcIndex + 1 < input.count {
                let a = input[srcIndex]
                let b = input[srcIndex + 1]
                output.append(a + (b - a) * frac)
            } else {
                output.append(input[input.count - 1])
            }
        }

        return output
    }

    private func stringAt(_ data: Data, offset: Int, length: Int) -> String {
        guard offset >= 0, length >= 0, offset + length <= data.count else {
            return ""
        }
        return String(decoding: data[offset ..< (offset + length)], as: UTF8.self)
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        guard offset + 1 < data.count else {
            return 0
        }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        guard offset + 3 < data.count else {
            return 0
        }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func categoryOptionsString(_ options: AVAudioSession.CategoryOptions) -> String {
        var items: [String] = []
        if options.contains(.mixWithOthers) { items.append("mixWithOthers") }
        if options.contains(.duckOthers) { items.append("duckOthers") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { items.append("interruptSpokenAudioAndMixWithOthers") }
        if options.contains(.allowBluetoothHFP) { items.append("allowBluetoothHFP") }
        if options.contains(.allowBluetoothA2DP) { items.append("allowBluetoothA2DP") }
        if options.contains(.allowAirPlay) { items.append("allowAirPlay") }
        if options.contains(.defaultToSpeaker) { items.append("defaultToSpeaker") }
        if options.contains(.overrideMutedMicrophoneInterruption) { items.append("overrideMutedMicInterruption") }
        return items.isEmpty ? "[]" : "[\(items.joined(separator: ","))]"
    }

    private func subtypeName(_ subtype: OSType) -> String {
        if subtype == kAudioUnitSubType_VoiceProcessingIO {
            return "VoiceProcessingIO"
        }
        if subtype == kAudioUnitSubType_RemoteIO {
            return "RemoteIO"
        }
        return "unknown(\(subtype))"
    }

    private func checkStatus(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw EngineError.osStatus(operation: operation, status: status)
        }
    }

    private func log(_ message: String) {
        logHandler(message)
    }
}
