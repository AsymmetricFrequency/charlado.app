import AVFoundation
#if canImport(sherpa_onnx)
import sherpa_onnx
#endif

/// 16 kHz mono Float32, the input whisper and the diarization models expect.
enum MonoAudio {
    static func samples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target)
        else { throw CocoaError(.fileReadUnsupportedScheme) }
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1024)
        let chunk: AVAudioFrameCount = 32_768
        var finished = false
        while !finished {
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk) else { break }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk),
                      (try? file.read(into: input)) != nil, input.frameLength > 0
                else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return input
            }
            if let error { throw error }
            if let data = output.floatChannelData, output.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
            }
            finished = status == .endOfStream || status == .error || output.frameLength == 0
        }
        return samples
    }
}

/// Tells meeting speakers apart by voice, entirely on the Mac: sherpa-onnx with pyannote segmentation-3.0
/// and the 3D-Speaker CAM++ voice embedding, both shipped in the app bundle.
enum SpeakerDiarizer {
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "speakerDiarization") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "speakerDiarization") }
    }

    static var isAvailable: Bool {
        #if canImport(sherpa_onnx)
        return models != nil
        #else
        return false
        #endif
    }

    #if canImport(sherpa_onnx)
    private static var models: (segmentation: URL, embedding: URL)? {
        guard let segmentation = Bundle.main.url(forResource: "segmentation", withExtension: "onnx"),
              let embedding = Bundle.main.url(forResource: "speaker-embedding", withExtension: "onnx")
        else { return nil }
        return (segmentation, embedding)
    }
    #endif

    /// Speaker turns in seconds from the start of the file. Runs synchronously; call it off the main thread.
    static func diarize(_ audio: URL, threshold: Float = 0.5) throws -> [SpeakerTurn] {
        #if canImport(sherpa_onnx)
        guard let models else { throw CocoaError(.fileNoSuchFile) }
        let samples = try MonoAudio.samples(from: audio)
        // Under a second of audio has nothing to separate.
        guard samples.count > 16_000 else { return [] }
        let threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
        return try models.segmentation.path.withCString { segmentation in
            try models.embedding.path.withCString { embedding in
                try "cpu".withCString { provider in
                    var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
                    config.segmentation.pyannote.model = segmentation
                    config.segmentation.num_threads = threads
                    config.segmentation.provider = provider
                    config.embedding.model = embedding
                    config.embedding.num_threads = threads
                    config.embedding.provider = provider
                    config.clustering.num_clusters = -1
                    config.clustering.threshold = threshold
                    config.min_duration_on = 0.3
                    config.min_duration_off = 0.5
                    guard let diarizer = SherpaOnnxCreateOfflineSpeakerDiarization(&config) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    defer { SherpaOnnxDestroyOfflineSpeakerDiarization(diarizer) }
                    guard let result = samples.withUnsafeBufferPointer({
                        SherpaOnnxOfflineSpeakerDiarizationProcess(diarizer, $0.baseAddress, Int32($0.count))
                    }) else { throw NSError(domain: "Charlado.diarization", code: 1) }
                    defer { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) }
                    let count = Int(SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result))
                    guard count > 0, let segments = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result)
                    else { return [] }
                    defer { SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segments) }
                    return (0..<count).map {
                        SpeakerTurn(start: Double(segments[$0].start), end: Double(segments[$0].end),
                                    speaker: Int(segments[$0].speaker))
                    }
                }
            }
        }
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}
