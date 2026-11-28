#if canImport(whisper)
import AVFoundation
import whisper

/// Mixed ES + EN transcription inside the sandbox: whisper.cpp linked as a framework and the model shipped in
/// the app bundle, so the App Store build needs neither helper processes nor network access.
enum EmbeddedWhisper {
    static var model: URL? { Bundle.main.url(forResource: "ggml-base-q5_1", withExtension: "bin") }

    static func transcribe(_ audio: URL, terms: [String]) throws -> [TranscriptSegment] {
        guard let model else { throw CocoaError(.fileNoSuchFile) }
        let samples = try monoSamples(from: audio)
        guard !samples.isEmpty else { return [] }

        whisper_log_set({ _, _, _ in }, nil)
        var contextParams = whisper_context_default_params()
        contextParams.use_gpu = true
        guard let context = whisper_init_from_file_with_params(model.path, contextParams) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { whisper_free(context) }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.translate = false
        params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        let language = strdup("auto")
        let prompt = terms.isEmpty ? nil : strdup(terms.joined(separator: ", "))
        defer { free(language); free(prompt) }
        params.language = UnsafePointer(language)
        params.initial_prompt = prompt.map { UnsafePointer($0) }

        let status = samples.withUnsafeBufferPointer {
            whisper_full(context, params, $0.baseAddress, Int32($0.count))
        }
        guard status == 0 else { throw NSError(domain: "Charlado.whisper", code: Int(status)) }
        return (0..<whisper_full_n_segments(context)).compactMap { index in
            guard let raw = whisper_full_get_segment_text(context, index) else { return nil }
            let text = clean(String(cString: raw))
            // t0 is in centiseconds.
            return text.isEmpty ? nil : TranscriptSegment(seconds: Double(whisper_full_get_segment_t0(context, index)) / 100,
                                                         text: text)
        }
    }

    /// 16 kHz mono Float32, the input whisper expects.
    private static func monoSamples(from url: URL) throws -> [Float] {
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
#endif
