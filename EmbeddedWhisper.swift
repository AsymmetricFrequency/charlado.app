#if canImport(whisper)
import AVFoundation
import whisper

/// Mixed ES + EN transcription inside the sandbox: whisper.cpp linked as a framework and the model shipped in
/// the app bundle, so the App Store build needs neither helper processes nor network access.
enum EmbeddedWhisper {
    static var model: URL? { Bundle.main.url(forResource: "ggml-base-q5_1", withExtension: "bin") }

    static func transcribe(_ audio: URL, terms: [String]) throws -> [TranscriptSegment] {
        guard let model else { throw CocoaError(.fileNoSuchFile) }
        let samples = try MonoAudio.samples(from: audio)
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
            // t0 and t1 are in centiseconds.
            return text.isEmpty ? nil : TranscriptSegment(seconds: Double(whisper_full_get_segment_t0(context, index)) / 100,
                                                         text: text,
                                                         end: Double(whisper_full_get_segment_t1(context, index)) / 100)
        }
    }
}
#endif
