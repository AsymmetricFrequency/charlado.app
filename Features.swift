import AppKit
import Foundation
import UniformTypeIdentifiers

struct TranscriptSegment: Codable {
    let seconds: Double
    let text: String
    var source: String? = nil
    /// Speaker key from diarization: "P1" (single microphone), "S1" (room side of a call) or "R1" (remote side).
    var speaker: String? = nil
    var end: Double? = nil
    /// Word timings from the recognizer, used only while assigning speakers; never saved.
    var words: [TimedWord] = []

    private enum CodingKeys: String, CodingKey { case seconds, text, source, speaker, end }
}

extension TranscriptSegment {
    /// The same segment moved `offset` seconds later on the meeting timeline and tagged with its audio source.
    func placed(after offset: Double, source: String?) -> TranscriptSegment {
        TranscriptSegment(seconds: seconds + offset, text: text, source: source, speaker: speaker,
                          end: end.map { $0 + offset },
                          words: words.map { TimedWord(start: $0.start + offset, end: $0.end + offset, text: $0.text) })
    }
}

struct TimedWord {
    let start: Double
    let end: Double
    let text: String
}

struct SpeakerTurn {
    let start: Double
    let end: Double
    let speaker: Int
}

enum SpeakerLabels {
    static func defaultName(_ key: String) -> String {
        let number = key.dropFirst()
        switch key.first {
        case "S": return L("Sala \(number)", "Room \(number)")
        case "R": return L("Remoto \(number)", "Remote \(number)")
        default: return L("Persona \(number)", "Person \(number)")
        }
    }

    /// Sort keys as P1, P2 … P10, then room and remote speakers.
    static func ordered(_ keys: some Sequence<String>) -> [String] {
        Set(keys).sorted { ($0.first ?? " ", Int($0.dropFirst()) ?? 0) < ($1.first ?? " ", Int($1.dropFirst()) ?? 0) }
    }
}

/// Gives each transcript segment the diarized speaker it overlaps most. Segments with word timings are split
/// where the speaker changes, so a quick exchange inside one recognizer result is still attributed correctly.
enum SpeakerAssignment {
    static func assign(_ segments: [TranscriptSegment], turns: [SpeakerTurn], prefix: String) -> [TranscriptSegment] {
        guard !turns.isEmpty else { return segments }
        var numbers: [Int: Int] = [:]
        for turn in turns.sorted(by: { $0.start < $1.start }) where numbers[turn.speaker] == nil {
            numbers[turn.speaker] = numbers.count + 1
        }
        func key(_ start: Double, _ end: Double) -> String? {
            var overlap: [Int: Double] = [:]
            for turn in turns {
                let shared = min(end, turn.end) - max(start, turn.start)
                if shared > 0 { overlap[turn.speaker, default: 0] += shared }
            }
            let speaker = overlap.max { $0.value < $1.value }?.key ?? turns
                .map { ($0.speaker, max($0.start - end, start - $0.end)) }
                .filter { $0.1 < 2 }
                .min { $0.1 < $1.1 }?.0
            return speaker.flatMap { numbers[$0] }.map { prefix + String($0) }
        }
        return segments.enumerated().flatMap { index, segment -> [TranscriptSegment] in
            let next = segments.indices.contains(index + 1) ? segments[index + 1].seconds : segment.seconds + 6
            let end = max(segment.end ?? min(next, segment.seconds + 30), segment.seconds + 0.5)
            guard segment.words.count > 1 else {
                var copy = segment
                copy.speaker = key(segment.seconds, end)
                copy.end = segment.end ?? end
                return [copy]
            }
            var runs: [(speaker: String?, words: [TimedWord])] = []
            for word in segment.words {
                let speaker = key(word.start, max(word.end, word.start + 0.05))
                if let last = runs.last, last.speaker == speaker {
                    runs[runs.count - 1].words.append(word)
                } else {
                    runs.append((speaker, [word]))
                }
            }
            // A lone word attributed to someone else is usually a misplaced boundary: keep it with its neighbors.
            var merged: [(speaker: String?, words: [TimedWord])] = []
            for run in runs {
                if let last = merged.last, last.speaker == run.speaker || run.words.count == 1 {
                    merged[merged.count - 1].words += run.words
                } else if merged.count == 1, merged[0].words.count == 1 {
                    merged[0] = (run.speaker, merged[0].words + run.words)
                } else {
                    merged.append(run)
                }
            }
            // Voice boundaries land a word early or late; snap them to a nearby sentence end.
            func endsSentence(_ word: TimedWord) -> Bool {
                word.text.trimmingCharacters(in: .whitespaces).last.map { ".?!…".contains($0) } ?? false
            }
            for index in merged.indices.dropFirst() {
                let previous = merged[index - 1].words
                let current = merged[index].words
                guard let last = previous.last, !endsSentence(last) else { continue }
                if let stop = previous.dropLast().suffix(2).lastIndex(where: endsSentence), previous.count - stop - 1 < current.count {
                    merged[index].words = Array(previous[(stop + 1)...]) + current
                    merged[index - 1].words = Array(previous[...stop])
                } else if let stop = current.prefix(2).firstIndex(where: endsSentence), stop + 1 < current.count {
                    merged[index - 1].words = previous + current[...stop]
                    merged[index].words = Array(current[(stop + 1)...])
                }
            }
            return merged.map { run in
                // Recognizer pieces carry their own spacing; join them as spoken and normalize the gaps.
                let text = run.words.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return TranscriptSegment(seconds: run.words[0].start, text: text, source: segment.source,
                                         speaker: run.speaker, end: run.words.last?.end)
            }.filter { !$0.text.isEmpty }
        }
    }
}

enum CharladoFiles {
    static let root = ProcessInfo.processInfo.environment["CHARLADO_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? URL.applicationSupportDirectory.appending(path: "Charlado", directoryHint: .isDirectory)
    static let meetings = root.appending(path: "Meetings", directoryHint: .isDirectory)
    static let shared = root.appending(path: "Shared Meetings", directoryHint: .isDirectory)
    static let model = root.appending(path: "Models/ggml-base-q5_1.bin")
}

enum PersonalVocabulary {
    private static let words = try! NSRegularExpression(pattern: #"[\p{L}][\p{L}\p{M}\p{N}_'’.-]*"#)

    static var terms: [String] {
        UserDefaults.standard.stringArray(forKey: "vocabulary") ?? []
    }

    static func save(_ items: [String]) {
        var seen = Set<String>()
        let clean = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 50 && seen.insert($0.lowercased()).inserted }
        UserDefaults.standard.set(Array(clean.prefix(30)), forKey: "vocabulary")
    }

    static func suggestions(before: String, after: String, existing: [String]) -> [String] {
        guard before != after, existing.count < 30 else { return [] }
        func tokenize(_ text: String) -> [String] {
            words.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range, in: text).map { String(text[$0]).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            }
        }
        let old = tokenize(before)
        let new = tokenize(after)
        let oldKeys = old.map { $0.lowercased() }
        let newKeys = new.map { $0.lowercased() }
        let common = min(old.count, new.count)
        var first = 0
        while first < common, oldKeys[first] == newKeys[first] { first += 1 }
        var oldEnd = old.count
        var newEnd = new.count
        while oldEnd > first, newEnd > first, oldKeys[oldEnd - 1] == newKeys[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        guard oldEnd > first, newEnd > first, oldEnd - first <= 800, newEnd - first <= 800 else { return [] }
        let previous = Array(oldKeys[first..<oldEnd])
        let revised = Array(newKeys[first..<newEnd])
        let diff = revised.difference(from: previous)
        let removals = Set(diff.removals.map { change -> Int in
            if case let .remove(offset, _, _) = change { return offset }
            return -1
        })
        let insertions = Set(diff.insertions.map { change -> Int in
            if case let .insert(offset, _, _) = change { return offset }
            return -1
        })
        var seen = Set(existing.map { $0.lowercased() })
        var found: [String] = []
        var i = 0
        var j = 0
        let limit = min(5, 30 - existing.count)
        while (i < previous.count || j < revised.count) && found.count < limit {
            let removedStart = i
            let insertedStart = j
            while removals.contains(i) { i += 1 }
            while insertions.contains(j) { j += 1 }
            if (1...5).contains(i - removedStart), (1...3).contains(j - insertedStart) {
                let term = new[(first + insertedStart)..<(first + j)].joined(separator: " ")
                if term.count <= 50, seen.insert(term.lowercased()).inserted { found.append(term) }
            }
            if i < previous.count, j < revised.count {
                i += 1
                j += 1
            } else {
                break
            }
        }
        return found
    }

    static func offerCorrections(before: String, after: String, in window: NSWindow,
                                 onAdded: @escaping (Int) -> Void) {
        let suggestions = suggestions(before: before, after: after, existing: terms)
        guard !suggestions.isEmpty, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Añadir al vocabulario", "Add to vocabulary")
        alert.informativeText = L("Charlado puede usar los términos seleccionados como ayuda en futuros dictados mixtos.", "Charlado can use the selected terms to help future mixed dictations.")
        alert.addButton(withTitle: L("Añadir seleccionados", "Add selected"))
        alert.addButton(withTitle: L("Ahora no", "Not now"))
        let choices = suggestions.map { term in
            let button = NSButton(checkboxWithTitle: term, target: nil, action: nil)
            button.state = .on
            return button
        }
        let list = NSStackView(views: choices)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 5
        list.frame = NSRect(origin: .zero, size: list.fittingSize)
        alert.accessoryView = list
        alert.beginSheetModal(for: window) { result in
            guard result == .alertFirstButtonReturn else { return }
            let before = terms
            save(before + choices.filter { $0.state == .on }.map(\.title))
            onAdded(terms.count - before.count)
        }
    }

    static func apply(_ terms: [String], to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !terms.isEmpty else { return segments }
        let byName = Dictionary(terms.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let choices = terms.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        guard let pattern = try? NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}_])(?:\(choices))(?![\\p{L}\\p{N}_])",
            options: [.caseInsensitive]) else { return segments }
        return segments.map { segment in
            let result = NSMutableString(string: segment.text)
            let range = NSRange(segment.text.startIndex..., in: segment.text)
            for match in pattern.matches(in: segment.text, range: range).reversed() {
                if let spelling = byName[result.substring(with: match.range).lowercased()] {
                    result.replaceCharacters(in: match.range, with: spelling)
                }
            }
            return TranscriptSegment(seconds: segment.seconds, text: String(result), source: segment.source,
                                     speaker: segment.speaker, end: segment.end)
        }
    }
}

enum MixedSpeech {
    static var executable: URL? {
        #if APPSTORE
        return nil
        #else
        return ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
        #endif
    }

    static var isReady: Bool {
        #if APPSTORE && canImport(whisper)
        return EmbeddedWhisper.model != nil
        #else
        return executable != nil && FileManager.default.isReadableFile(atPath: CharladoFiles.model.path)
        #endif
    }

    static func transcribe(_ audio: URL, terms: [String]) async throws -> [TranscriptSegment] {
        #if APPSTORE && canImport(whisper)
        return try await Task.detached(priority: .userInitiated) {
            try EmbeddedWhisper.transcribe(audio, terms: terms)
        }.value
        #else
        guard let executable, isReady else {
            throw CocoaError(.fileNoSuchFile)
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let wave = directory.appending(path: "input.wav")
        let output = directory.appending(path: "transcript")
        try run(URL(fileURLWithPath: "/usr/bin/afconvert"),
                ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", audio.path, wave.path])
        try Task.checkCancellation()
        var args = ["-m", CharladoFiles.model.path, "-f", wave.path, "-l", "auto",
                    "-oj", "-of", output.path, "-np"]
        if !terms.isEmpty { args += ["--prompt", terms.joined(separator: ", ")] }
        try run(executable, args)
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(Output.self, from: Data(contentsOf: output.appendingPathExtension("json")))
        return result.transcription.compactMap {
            let text = clean($0.text)
            return text.isEmpty ? nil : TranscriptSegment(seconds: $0.offsets.from / 1000, text: text,
                                                          end: $0.offsets.to / 1000)
        }
        #endif
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws {
        #if APPSTORE
        throw CocoaError(.featureUnsupported)
        #else
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "Charlado.\(executable.lastPathComponent)", code: Int(process.terminationStatus))
        }
        #endif
    }

    private struct Output: Decodable {
        struct Segment: Decodable {
            struct Offsets: Decodable { let from: Double; let to: Double }
            let offsets: Offsets
            let text: String
        }
        let transcription: [Segment]
    }
}

struct MeetingNote: Codable {
    let id: UUID
    let date: Date
    var title: String
    let language: String
    let markers: [Double]
    let segments: [TranscriptSegment]
    var notes: String
    var captureWarning: String? = nil
    var editedTranscript: String? = nil
    var draft: String? = nil
    var speakerNames: [String: String]? = nil

    var speakers: [String] { SpeakerLabels.ordered(segments.compactMap(\.speaker)) }

    func speakerName(_ key: String) -> String {
        speakerNames?[key].flatMap { $0.isEmpty ? nil : $0 } ?? SpeakerLabels.defaultName(key)
    }

    var transcriptText: String {
        editedTranscript ?? segments.map {
            let label = $0.speaker.map(speakerName) ?? $0.source
            let speaker = label.map { " **\($0):**" } ?? ""
            return "**\(Self.timestamp($0.seconds))**\(speaker) \($0.text)"
        }.joined(separator: "\n\n")
    }

    /// Renames a speaker everywhere the old name was already written out: edited transcript and draft.
    mutating func rename(_ key: String, to name: String) {
        let old = speakerName(key)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "\n", with: " ")
        var names = speakerNames ?? [:]
        names[key] = clean.isEmpty || clean == SpeakerLabels.defaultName(key) ? nil : clean
        speakerNames = names.isEmpty ? nil : names
        let new = speakerName(key)
        guard old != new else { return }
        editedTranscript = editedTranscript?.replacingOccurrences(of: "**\(old):**", with: "**\(new):**")
        if let draft {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: old) + "(?![\\p{L}\\p{N}])"
            self.draft = draft.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: new),
                                                    options: .regularExpression)
        }
    }

    var markdown: String {
        let points = markers.map { "- \(Self.timestamp($0))" }.joined(separator: "\n")
        let warning = captureWarning.map { "\n> \($0)\n" } ?? ""
        let draftSection = draft.map { L("## Borrador de la reunión\n\n", "## Meeting draft\n\n") + $0 + "\n\n" } ?? ""
        let attendees = speakers.isEmpty ? "" :
            "\n" + L("Participantes: ", "Participants: ") + speakers.map(speakerName).joined(separator: ", ") + "\n"
        return """
        # \(title)

        \(date.formatted(date: .abbreviated, time: .shortened)) · \(language)
        \(attendees)\(warning)
        \(draftSection)## \(L("Notas de la reunión", "Meeting notes"))

        \(notes)

        ## \(L("Momentos marcados", "Marked moments"))

        \(points)

        ## \(L("Transcripción", "Transcript"))

        \(transcriptText)
        """
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? min(max(0, seconds), Double(Int32.max)) : 0)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func list(in directory: URL) -> [MeetingNote] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "json",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url)
            else { return nil }
            return try? JSONDecoder().decode(MeetingNote.self, from: data)
        }.sorted { $0.date > $1.date }
    }

    func save(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: location(in: directory), options: .atomic)
    }

    func location(in directory: URL) -> URL {
        directory.appending(path: id.uuidString + ".json")
    }
}

struct MeetingSearchHit {
    let meetingID: UUID
    let title: String
    let minute: String?
    let preview: String
    let range: NSRange
}

enum MeetingSearch {
    private static let stamps = try! NSRegularExpression(pattern: #"(?m)^\*\*([0-9]+:[0-5][0-9])\*\*[ \t]*"#)

    static func find(_ query: String, in meetings: [MeetingNote]) -> [MeetingSearchHit] {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return [] }
        return meetings.flatMap { meeting -> [MeetingSearchHit] in
            let text = meeting.transcriptText as NSString
            let whole = NSRange(location: 0, length: text.length)
            let matches = stamps.matches(in: text as String, range: whole)
            let starts = [0] + matches.map { NSMaxRange($0.range) }
            let ends = matches.map { $0.range.location } + [text.length]
            return starts.indices.compactMap { index in
                let block = NSRange(location: starts[index], length: ends[index] - starts[index])
                let hit = text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive], range: block)
                guard hit.location != NSNotFound else { return nil }
                let minute = index == 0 ? nil : text.substring(with: matches[index - 1].range(at: 1))
                let previewStart = max(block.location, hit.location - 28)
                let previewEnd = min(NSMaxRange(block), NSMaxRange(hit) + 48)
                let previewRange = text.rangeOfComposedCharacterSequences(
                    for: NSRange(location: previewStart, length: previewEnd - previewStart))
                let preview = text.substring(with: previewRange)
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return MeetingSearchHit(meetingID: meeting.id, title: meeting.title,
                                        minute: minute, preview: preview, range: hit)
            }
        }
    }
}

/// Shows the transcript's Markdown markers (**00:12** **Ana:**) as bold text with the asterisks hidden.
/// The underlying string keeps the markers, so search ranges and edits stay in sync with the saved note.
final class TranscriptStyler: NSObject, NSTextStorageDelegate {
    private static let bold = try! NSRegularExpression(pattern: #"\*\*([^*\n]+)\*\*"#)
    private let font: NSFont

    init(font: NSFont) { self.font = font }

    func textStorage(_ storage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.addAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: whole)
        let hidden: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 0.1),
                                                     .foregroundColor: NSColor.clear]
        let strong = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        for match in Self.bold.matches(in: storage.string, range: whole) {
            let inner = match.range(at: 1)
            storage.addAttributes(hidden, range: NSRange(location: match.range.location, length: 2))
            storage.addAttributes(hidden, range: NSRange(location: NSMaxRange(inner), length: 2))
            storage.addAttribute(.font, value: strong, range: inner)
        }
    }
}

final class MeetingLibrary: NSObject {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 640),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let picker = NSPopUpButton()
    private let search = NSSearchField()
    private let results = NSPopUpButton()
    private let resultCount = NSTextField(labelWithString: "")
    private let resultRow = NSStackView()
    private lazy var jump = NSButton(title: L("Ir al fragmento", "Go to passage"), target: self, action: #selector(jumpToResult))
    private var hits: [MeetingSearchHit] = []
    private let titleField = NSTextField(string: "")
    private let notesField = NSTextField(string: "")
    private let transcript = NSTextView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let accessStatus = NSTextField(labelWithString: "")
    private var selectionActions: [NSButton] = []
    private lazy var share = NSButton(title: L("Compartir con MCP", "Share with MCP"), target: self, action: #selector(toggleShare))
    private lazy var speakersButton = NSButton(title: L("Hablantes…", "Speakers…"), target: self, action: #selector(showSpeakers))
    private var entries: [MeetingNote] = []
    private let transcriptStyler = TranscriptStyler(font: .systemFont(ofSize: 14))

    override init() {
        super.init()
        window.title = L("Reuniones · Charlado", "Meetings · Charlado")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 630, height: 580)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = CharladoMark.paper
        let heading = NSTextField(labelWithString: L("Reuniones", "Meetings"))
        heading.font = .systemFont(ofSize: 30, weight: .heavy)
        let access = NSButton(title: L("Configurar MCP…", "Set up MCP…"), target: self, action: #selector(showConnections))
        let header = NSStackView(views: [heading, NSView(), access])
        header.alignment = .centerY
        accessStatus.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        accessStatus.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        picker.target = self
        picker.action = #selector(selectMeeting)
        picker.setAccessibilityLabel(L("Reunión seleccionada", "Selected meeting"))
        search.placeholderString = L("Buscar una frase en todas las reuniones", "Search a phrase across all meetings")
        search.setAccessibilityLabel(L("Buscar en todas las reuniones", "Search all meetings"))
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(updateSearch)
        results.setAccessibilityLabel(L("Resultados de búsqueda", "Search results"))
        results.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        resultCount.font = .systemFont(ofSize: 12)
        resultCount.textColor = .secondaryLabelColor
        resultRow.alignment = .centerY
        resultRow.spacing = 8
        for view in [results, jump, resultCount] { resultRow.addArrangedSubview(view) }
        resultRow.isHidden = true
        titleField.placeholderString = L("Título de la reunión", "Meeting title")
        titleField.setAccessibilityLabel(L("Título de la reunión", "Meeting title"))
        notesField.placeholderString = L("Decisiones, tareas y preguntas abiertas", "Decisions, tasks and open questions")
        notesField.setAccessibilityLabel(L("Notas de la reunión", "Meeting notes"))
        transcript.isEditable = false
        transcript.isRichText = false
        transcript.setAccessibilityLabel(L("Transcripción editable", "Editable transcript"))
        transcript.font = .systemFont(ofSize: 14)
        transcript.textStorage?.delegate = transcriptStyler
        transcript.textContainerInset = NSSize(width: 10, height: 10)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = transcript
        transcript.isVerticallyResizable = true
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        selectionActions = [
            NSButton(title: L("Decisiones y tareas…", "Decisions and tasks…"), target: self, action: #selector(showDraft)),
            NSButton(title: L("Guardar cambios", "Save changes"), target: self, action: #selector(save)),
            NSButton(title: L("Copiar para IA", "Copy for AI"), target: self, action: #selector(copyMeeting)),
            NSButton(title: L("Exportar PDF", "Export PDF"), target: self, action: #selector(exportPDF)),
            NSButton(title: L("Exportar .md", "Export .md"), target: self, action: #selector(exportMarkdown))
        ]
        let actions = NSStackView(views: selectionActions)
        actions.spacing = 8
        let sharing = NSStackView(views: [accessStatus, NSView(), speakersButton, share])
        sharing.alignment = .centerY
        let rows = NSStackView(views: [header, search, resultRow, picker, titleField, notesField, sharing, scroll, actions, message])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 12
        rows.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            rows.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            rows.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: rows.widthAnchor),
            search.widthAnchor.constraint(equalTo: rows.widthAnchor),
            resultRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            sharing.widthAnchor.constraint(equalTo: rows.widthAnchor),
            picker.widthAnchor.constraint(equalTo: rows.widthAnchor),
            titleField.widthAnchor.constraint(equalTo: rows.widthAnchor),
            notesField.widthAnchor.constraint(equalTo: rows.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: rows.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            message.widthAnchor.constraint(equalTo: rows.widthAnchor)
        ])
        window.center()
    }

    func open(selecting id: UUID? = nil) {
        if id == nil, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        entries = MeetingNote.list(in: CharladoFiles.meetings)
        picker.removeAllItems()
        picker.addItems(withTitles: entries.enumerated().map { "\($0.offset + 1). \($0.element.title)" })
        if let id, let index = entries.firstIndex(where: { $0.id == id }) { picker.selectItem(at: index) }
        selectMeeting()
        updateSearch()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func updateSearch() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        resultRow.isHidden = query.isEmpty
        let matches = MeetingSearch.find(query, in: entries)
        hits = Array(matches.prefix(100))
        results.removeAllItems()
        results.addItems(withTitles: hits.enumerated().map { index, hit in
            "\(index + 1). \(hit.minute ?? L("Sin minuto", "No time")) · \(hit.title) · \(hit.preview)"
        })
        results.isHidden = hits.isEmpty
        jump.isHidden = hits.isEmpty
        switch matches.count {
        case 0: resultCount.stringValue = L("Sin coincidencias", "No matches")
        case 1: resultCount.stringValue = L("1 coincidencia", "1 match")
        case 2...100: resultCount.stringValue = L("\(matches.count) coincidencias", "\(matches.count) matches")
        default: resultCount.stringValue = L("100 de \(matches.count)", "100 of \(matches.count)")
        }
    }

    @objc private func jumpToResult() {
        guard hits.indices.contains(results.indexOfSelectedItem) else { return }
        let hit = hits[results.indexOfSelectedItem]
        guard let index = entries.firstIndex(where: { $0.id == hit.meetingID }) else { return }
        if let selected, let edited,
           edited.title != selected.title || edited.notes != selected.notes ||
               edited.transcriptText != selected.transcriptText {
            message.stringValue = L("Guarda los cambios antes de abrir un resultado de búsqueda.", "Save your changes before opening a search result.")
            return
        }
        picker.selectItem(at: index)
        selectMeeting()
        window.makeFirstResponder(transcript)
        transcript.setSelectedRange(hit.range)
        transcript.scrollRangeToVisible(hit.range)
        message.stringValue = hit.minute.map { L("Fragmento en \($0)", "Passage at \($0)") } ?? L("Fragmento sin marca de tiempo", "Passage without a timestamp")
    }

    private var selected: MeetingNote? {
        guard entries.indices.contains(picker.indexOfSelectedItem) else { return nil }
        return entries[picker.indexOfSelectedItem]
    }

    private var edited: MeetingNote? {
        guard var note = selected else { return nil }
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { note.title = title }
        note.notes = notesField.stringValue
        if transcript.string != note.transcriptText { note.editedTranscript = transcript.string }
        return note
    }

    private func isShared(_ note: MeetingNote) -> Bool {
        FileManager.default.fileExists(atPath: note.location(in: CharladoFiles.shared).path)
    }

    @objc private func selectMeeting() {
        titleField.stringValue = selected?.title ?? ""
        notesField.stringValue = selected?.notes ?? ""
        transcript.isEditable = selected != nil
        transcript.string = selected?.transcriptText ?? L("Aún no hay reuniones. Inicia una desde la barra de menú.", "No meetings yet. Start one from the menu bar.")
        let shared = selected.map(isShared) == true
        share.title = shared ? L("Retirar acceso MCP", "Remove MCP access") : L("Compartir con MCP", "Share with MCP")
        accessStatus.stringValue = selected == nil ? L("SIN REUNIONES", "NO MEETINGS") :
            (shared ? L("ACCESO MCP · COMPARTIDA", "MCP ACCESS · SHARED") : L("ACCESO MCP · PRIVADA", "MCP ACCESS · PRIVATE"))
        for button in selectionActions + [share] { button.isEnabled = selected != nil }
        speakersButton.isHidden = selected?.speakers.isEmpty ?? true
        titleField.isEditable = selected != nil
        notesField.isEditable = selected != nil
        let marks = selected?.markers.map(MeetingNote.timestamp).joined(separator: " · ") ?? ""
        message.stringValue = [selected?.captureWarning, marks.isEmpty ? nil : L("Marcas · ", "Marks · ") + marks]
            .compactMap { $0 }.joined(separator: "\n")
    }

    @objc private func save() {
        guard let note = edited, let original = selected else { return }
        do {
            try note.save(in: CharladoFiles.meetings)
            if isShared(note) { try note.save(in: CharladoFiles.shared) }
            open(selecting: note.id)
            message.stringValue = L("Cambios guardados", "Changes saved")
            PersonalVocabulary.offerCorrections(before: original.transcriptText, after: note.transcriptText,
                                                in: window) { count in
                if count > 0 { self.message.stringValue = L("Vocabulario actualizado", "Vocabulary updated") }
            }
        } catch { message.stringValue = L("No se pudieron guardar los cambios", "Couldn't save the changes") }
    }

    @objc func showDraft() {
        guard let note = selected, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Decisiones y tareas", "Decisions and tasks")
        alert.informativeText = L("Revisa el borrador antes de usarlo. Los minutos apuntan al inicio del fragmento de origen.", "Review the draft before using it. Times point to the start of the source passage.")
        alert.addButton(withTitle: L("Guardar borrador", "Save draft"))
        alert.addButton(withTitle: L("Cancelar", "Cancel"))

        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 245))
        editor.isRichText = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 9, height: 9)
        editor.string = note.draft ?? MeetingDraft.empty
        editor.setAccessibilityLabel(L("Borrador editable de decisiones y tareas", "Editable draft of decisions and tasks"))
        let scroll = NSScrollView(frame: editor.frame)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = editor
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = editor
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn,
                  let index = self.entries.firstIndex(where: { $0.id == note.id }) else { return }
            do {
                var updated = self.entries[index]
                updated.draft = editor.string
                try updated.save(in: CharladoFiles.meetings)
                self.entries[index] = updated
                if self.isShared(updated) { try updated.save(in: CharladoFiles.shared) }
                self.message.stringValue = L("Borrador guardado", "Draft saved")
            } catch {
                self.message.stringValue = L("No se pudo guardar el borrador", "Couldn't save the draft")
            }
        }
    }

    @objc private func copyMeeting() {
        guard let note = edited else { return }
        let request = L("""
        Resume esta reunión en decisiones, tareas y preguntas abiertas. Cita la marca de tiempo de cada punto.
        Si una tarea carece de responsable o fecha explícitos, indícalo. Usa la transcripción como evidencia.

        ---
        """, """
        Summarize this meeting into decisions, tasks and open questions. Cite the timestamp for each item.
        If a task has no explicit owner or due date, say so. Use the transcript as evidence.

        ---
        """)
        guard copyToClipboard(request + "\n\n" + note.markdown) else { return }
        message.stringValue = L("Reunión copiada. Puedes pegarla en ChatGPT o Claude", "Meeting copied. You can paste it into ChatGPT or Claude")
    }

    @objc private func showSpeakers() {
        guard let note = edited, !note.speakers.isEmpty, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Hablantes", "Speakers")
        alert.informativeText = L("""
        Charlado separó las voces de esta reunión. Ponle nombre a cada una: se usará en la transcripción, en \
        Decisiones y tareas y al exportar.
        """, """
        Charlado told the voices in this meeting apart. Name each one: the name is used in the transcript, \
        in Decisions and tasks and when exporting.
        """)
        alert.addButton(withTitle: L("Guardar nombres", "Save names"))
        alert.addButton(withTitle: L("Cancelar", "Cancel"))
        let counts = Dictionary(note.segments.compactMap(\.speaker).map { ($0, 1) }, uniquingKeysWith: +)
        let fields = note.speakers.map { key -> (String, NSTextField) in
            let field = NSTextField(string: note.speakerNames?[key] ?? "")
            field.placeholderString = SpeakerLabels.defaultName(key)
            field.setAccessibilityLabel(L("Nombre para \(SpeakerLabels.defaultName(key))", "Name for \(SpeakerLabels.defaultName(key))"))
            return (key, field)
        }
        let grid = NSGridView(views: fields.map { key, field in
            let label = NSTextField(labelWithString: SpeakerLabels.defaultName(key) + " · " +
                                    L("\(counts[key] ?? 0) fragmentos", "\(counts[key] ?? 0) passages"))
            label.textColor = .secondaryLabelColor
            return [label, field]
        })
        grid.column(at: 1).width = 220
        grid.rowSpacing = 8
        grid.frame = NSRect(x: 0, y: 0, width: 400, height: CGFloat(fields.count) * 30)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = fields.first?.1
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            var updated = note
            for (key, field) in fields { updated.rename(key, to: field.stringValue) }
            do {
                try updated.save(in: CharladoFiles.meetings)
                if self.isShared(updated) { try updated.save(in: CharladoFiles.shared) }
                self.open(selecting: updated.id)
                self.message.stringValue = L("Nombres guardados", "Names saved")
            } catch {
                self.message.stringValue = L("No se pudieron guardar los nombres", "Couldn't save the names")
            }
        }
    }

    @objc private func exportPDF() {
        guard let note = edited else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = note.title.replacingOccurrences(of: "/", with: "-") + ".pdf"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try MeetingPDF.data(for: note).write(to: url, options: .atomic)
                self.message.stringValue = L("Acta exportada en PDF", "Minutes exported as PDF")
            } catch { self.message.stringValue = L("No se pudo exportar el PDF", "Couldn't export the PDF") }
        }
    }

    @objc private func exportMarkdown() {
        guard let note = edited else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L("Reunión.md", "Meeting.md")
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try note.markdown.write(to: url, atomically: true, encoding: .utf8) }
            catch { self.message.stringValue = L("No se pudo exportar la reunión", "Couldn't export the meeting") }
        }
    }

    @objc func showConnections() {
        guard window.attachedSheet == nil else { return }
        let count = MeetingNote.list(in: CharladoFiles.shared).count
        let alert = NSAlert()
        alert.messageText = L("Conexiones MCP", "MCP connections")
        alert.informativeText = L("""
        \(count) reuniones disponibles para los clientes que configures. Comparte cada reunión desde la biblioteca.

        Claude Code se configura con un comando local. ChatGPT usa un túnel seguro. Verifica la conexión desde tu cliente antes de consultar una reunión.
        """, """
        \(count) meetings available to the clients you set up. Share each meeting from the library.

        Claude Code is set up with a local command. ChatGPT uses a secure tunnel. Check the connection from your client before asking about a meeting.
        """)
        alert.addButton(withTitle: L("Listo", "Done"))
        alert.addButton(withTitle: L("Copiar comando Claude Code", "Copy Claude Code command"))
        alert.addButton(withTitle: L("Copiar comando para túnel", "Copy tunnel command"))
        alert.beginSheetModal(for: window) { response in
            let executable = Bundle.main.executableURL?.path ?? ""
            let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
            if response == .alertSecondButtonReturn {
                copyToClipboard("claude mcp add --scope user --transport stdio charlado -- \(quoted) --mcp")
                self.message.stringValue = L("Comando de Claude Code copiado", "Claude Code command copied")
            } else if response == .alertThirdButtonReturn {
                copyToClipboard("\(quoted) --mcp")
                self.message.stringValue = L("Comando local copiado. Úsalo como mcp-command en el túnel", "Local command copied. Use it as mcp-command in the tunnel")
            }
        }
    }

    @objc private func toggleShare() {
        guard let note = selected else { return }
        do {
            if isShared(note) {
                try FileManager.default.removeItem(at: note.location(in: CharladoFiles.shared))
            } else {
                let alert = NSAlert()
                alert.messageText = L("Compartir esta reunión con MCP", "Share this meeting with MCP")
                alert.informativeText = L("Los clientes MCP que conectes podrán leer la transcripción y las notas de esta reunión.", "MCP clients you connect will be able to read this meeting's transcript and notes.")
                alert.addButton(withTitle: L("Compartir", "Share"))
                alert.addButton(withTitle: L("Cancelar", "Cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                guard let updated = edited else { return }
                try updated.save(in: CharladoFiles.meetings)
                try updated.save(in: CharladoFiles.shared)
                open(selecting: updated.id)
            }
            share.title = isShared(note) ? L("Retirar acceso MCP", "Remove MCP access") : L("Compartir con MCP", "Share with MCP")
            accessStatus.stringValue = isShared(note) ? L("ACCESO MCP · COMPARTIDA", "MCP ACCESS · SHARED") : L("ACCESO MCP · PRIVADA", "MCP ACCESS · PRIVATE")
            message.stringValue = isShared(note) ? L("Visible para el MCP local", "Visible to the local MCP") : L("Retirada del MCP local", "Removed from the local MCP")
        } catch { message.stringValue = L("No se pudo cambiar el acceso", "Couldn't change access") }
    }
}
