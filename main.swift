import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import OSLog
import Speech
import ScreenCaptureKit

private let diagnostics = Logger(subsystem: "local.agentbot.charlado", category: "dictation")

func clean(_ transcript: String) -> String {
    let text = transcript.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard let first = text.first else { return "" }
    return first.uppercased() + text.dropFirst()
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

struct Destination {
    private enum Focus {
        case editor(element: AXUIElement, selection: CFTypeRef?)
        case terminal(window: AXUIElement, element: AXUIElement?)
    }

    private let pid: pid_t
    private let bundleID: String
    private let focus: Focus

    private static func element(_ value: CFTypeRef?, belongingTo pid: pid_t) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid ? element : nil
    }

    static func current() -> Destination? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? "desconocida"
        let appElement = AXUIElementCreateApplication(pid)
        // Chromium exposes web editor accessibility after manual accessibility is enabled.
        if ["com.google.Chrome", "com.google.Chrome.beta", "com.microsoft.edgemac",
            "com.brave.Browser", "company.thebrowser.Browser"].contains(bundleID) {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        let focused = element(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute),
                              belongingTo: pid)
            ?? element(attribute(appElement, kAXFocusedUIElementAttribute), belongingTo: pid)

        if let focused, attribute(focused, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
            return nil
        }

        // Shell output can change AXSelectedTextRange even when the terminal pane stays focused.
        if bundleID == "com.apple.Terminal" || bundleID == "com.googlecode.iterm2" {
            guard !IsSecureEventInputEnabled(),
                  let window = element(attribute(appElement, kAXFocusedWindowAttribute), belongingTo: pid)
            else { return nil }
            return Destination(pid: pid, bundleID: bundleID, focus: .terminal(window: window, element: focused))
        }

        guard let focused, let role = attribute(focused, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
        else {
            diagnostics.notice("Sin campo compatible en \(bundleID, privacy: .public)")
            return nil
        }
        return Destination(pid: pid, bundleID: bundleID,
                           focus: .editor(element: focused, selection: attribute(focused, kAXSelectedTextRangeAttribute)))
    }

    func requestPaste() -> Bool {
        guard stillFocused() else {
            diagnostics.notice("Cambió el destino de pegado en \(bundleID, privacy: .public)")
            return false
        }
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else {
            diagnostics.notice("macOS no permitió solicitar el pegado en \(bundleID, privacy: .public)")
            return false
        }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        diagnostics.notice("Pegado solicitado en \(bundleID, privacy: .public)")
        return true
    }

    private func stillFocused() -> Bool {
        guard let current = Self.current(), pid == current.pid else { return false }
        switch (focus, current.focus) {
        case let (.editor(element, selection), .editor(other, otherSelection)):
            guard CFEqual(element, other) else { return false }
            guard let selection else { return true }
            return otherSelection.map { CFEqual(selection, $0) } ?? false
        case let (.terminal(window, element), .terminal(otherWindow, otherElement)):
            guard CFEqual(window, otherWindow) else { return false }
            if let element, let otherElement { return CFEqual(element, otherElement) }
            return element == nil && otherElement == nil
        default:
            return false
        }
    }
}

@discardableResult
func copyToClipboard(_ text: String) -> Bool {
    let board = NSPasteboard.general
    board.clearContents()
    return board.setString(text, forType: .string)
}

enum DictationLanguage: String, CaseIterable {
    case spanish = "es"
    case english = "en"
    case mixed = "mixed"

    /// The sandboxed App Store build offers mixed mode only when whisper.cpp is embedded in it.
    static var available: [DictationLanguage] {
        #if APPSTORE && !canImport(whisper)
        return [.spanish, .english]
        #else
        return allCases
        #endif
    }

    var title: String {
        switch self {
        case .spanish: return "Español"
        case .english: return "English"
        case .mixed: return L("Mixto ES + EN", "Mixed ES + EN")
        }
    }
    var localeIdentifiers: [String] {
        switch self {
        case .spanish: return ["es-CO", "es-MX", "es-ES", "es-US"]
        case .english: return ["en-US", "en-GB"]
        case .mixed: return []
        }
    }
}

private func audioWriter(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    return try AVAudioFile(forWriting: url, settings: settings,
                           commonFormat: format.commonFormat, interleaved: format.isInterleaved)
}

final class AudioCapture {
    enum Outcome {
        case recorded, empty, writeFailed
    }

    private let lock = NSLock()
    private let file: AVAudioFile
    private var frames: AVAudioFramePosition = 0
    private var writeFailed = false
    private var closed = false
    private var peak: Float = 0

    func takeLevel() -> Float {
        lock.withLock {
            let value = peak
            peak = 0
            return value
        }
    }

    init(url: URL, format: AVAudioFormat) throws {
        file = try audioWriter(at: url, format: format)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed, !writeFailed else { return }
            if let samples = buffer.floatChannelData?[0] {
                for frame in stride(from: 0, to: Int(buffer.frameLength), by: 16) {
                    peak = max(peak, abs(samples[frame * buffer.stride]))
                }
            }
            do {
                try file.write(from: buffer)
                frames += AVAudioFramePosition(buffer.frameLength)
            } catch {
                writeFailed = true
                diagnostics.error("Falló la escritura de audio: \((error as NSError).code)")
            }
        }
    }

    func finish() -> Outcome {
        lock.withLock {
            if !closed {
                closed = true
                file.close()
            }
            if writeFailed { return .writeFailed }
            return frames > 0 ? .recorded : .empty
        }
    }
}

enum LocalSpeech {
    static func prepare(_ language: DictationLanguage) async throws -> Locale {
        for identifier in language.localeIdentifiers {
            if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) {
                let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
                return locale
            }
        }
        throw NSError(domain: "CharladoSpeech", code: 1)
    }

    static func transcribe(_ url: URL, locale: Locale, terms: [String] = []) async throws -> [TranscriptSegment] {
        let paddedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: paddedURL) }
        try appendTrailingSilence(from: url, to: paddedURL)
        let audio = try AVAudioFile(forReading: paddedURL)
        // Word timings let meeting transcripts be split where the speaker changes.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            try await analyzer.setContext(context)
        }
        async let output = collect(transcriber)
        do {
            try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
            return try await output
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func appendTrailingSilence(from source: URL, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        let output = try audioWriter(at: destination, format: format)
        defer { output.close() }
        let silenceFrames = AVAudioFrameCount(format.sampleRate * 1.2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: silenceFrames) else {
            throw NSError(domain: "CharladoSpeech", code: 2)
        }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
        }

        // Give the recognizer room to finalize the word spoken just before release.
        buffer.frameLength = silenceFrames
        for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
        }
        try output.write(from: buffer)
    }

    private static func collect(_ transcriber: SpeechTranscriber) async throws -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        for try await result in transcriber.results where result.isFinal {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var words: [TimedWord] = []
            for run in result.text.runs {
                let piece = String(result.text[run.range].characters)
                if let range = run.audioTimeRange, range.duration.seconds.isFinite {
                    words.append(TimedWord(start: range.start.seconds, end: range.end.seconds, text: piece))
                } else if let last = words.popLast() {
                    words.append(TimedWord(start: last.start, end: last.end, text: last.text + piece))
                }
            }
            segments.append(TranscriptSegment(seconds: result.range.start.seconds, text: text,
                                              end: result.range.end.seconds, words: words))
        }
        return segments
    }
}

final class Dictation: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var speechLocale: Locale?
    private lazy var library = MeetingLibrary()
    private let meetingItem = NSMenuItem(title: L("Iniciar reunión", "Start meeting"), action: #selector(toggleMeeting), keyEquivalent: "")
    private let callItem = NSMenuItem(title: L("Grabar llamada…", "Record call…"), action: #selector(startCallMeeting), keyEquivalent: "")
    private var startingCall = false
    private let pauseItem = NSMenuItem(title: L("Pausar reunión", "Pause meeting"), action: #selector(toggleMeetingPause), keyEquivalent: "")
    private let markerItem = NSMenuItem(title: L("Marcar momento", "Mark moment"), action: #selector(markMeeting), keyEquivalent: "")
    private var meetingTimer: Timer?
    private var meterTimer: Timer?
    private lazy var meetingButton = NSButton(title: L("Iniciar reunión", "Start meeting"), target: self, action: #selector(toggleMeeting))
    private var language = UserDefaults.standard.string(forKey: "dictationLanguage")
        .flatMap(DictationLanguage.init(rawValue:))
        .flatMap { DictationLanguage.available.contains($0) ? $0 : nil } ?? .spanish
    private lazy var languagePicker: NSPopUpButton = {
        let picker = NSPopUpButton()
        picker.addItems(withTitles: DictationLanguage.available.map(\.title))
        picker.selectItem(at: DictationLanguage.available.firstIndex(of: language) ?? 0)
        picker.target = self
        picker.action = #selector(changeLanguage)
        picker.setAccessibilityLabel(L("Idioma del dictado", "Dictation language"))
        return picker
    }()
    private var preparingSpeech = false
    private var preparationFailed = false
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let message = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var fnTap: CFMachPort?
    private var fallbackKey: EventHotKeyRef?
    private var fallbackHandler: EventHandlerRef?
    private var fnDown = false
    private var fallbackDown = false
    private var setupWindow: NSWindow?
    private lazy var indicator = DictationIndicator(target: self, stopAction: #selector(stopMeetingFromIndicator),
                                                          pauseAction: #selector(toggleMeetingPause),
                                                          markerAction: #selector(markMeeting))
    private let fnStatus = NSTextField(labelWithString: L("Fn: esperando una pulsación", "Fn: waiting for a press"))
    private let setupStatus = NSTextField(wrappingLabelWithString: "")
    private let testResult = NSTextField(wrappingLabelWithString: L("El texto de prueba aparecerá aquí.", "Your test text will appear here."))
    private lazy var testButton = NSButton(title: L("Probar micrófono", "Test microphone"), target: self, action: #selector(testMicrophone))
    private var session: Recording?
    private var lastText = ""
    private var held = false

    private final class Recording {
        let engine = AVAudioEngine()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let destination: Destination?
        let isTest: Bool
        let isMeeting: Bool
        let startedAt = Date()
        let callAudio: CallAudio?
        var markers: [Double] = []
        var elapsed: Double = 0
        var resumedAt = ProcessInfo.processInfo.systemUptime
        var paused = false
        var task: Task<Void, Never>?
        var capture: AudioCapture?
        var captureOutcome: AudioCapture.Outcome = .empty
        var latest = ""
        var stopped = false

        init(isTest: Bool, isMeeting: Bool, callAudio: CallAudio?) {
            self.callAudio = callAudio
            self.isTest = isTest
            self.isMeeting = isMeeting
            destination = !isTest && !isMeeting && AXIsProcessTrusted() ? Destination.current() : nil
        }

        var activeDuration: Double {
            elapsed + (paused ? 0 : ProcessInfo.processInfo.systemUptime - resumedAt)
        }

        func stop() {
            guard !stopped else { return }
            stopped = true
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            captureOutcome = capture?.finish() ?? .empty
            capture = nil
        }

        /// Deletes the temporary microphone and call audio as soon as transcription and diarization are done.
        func discardAudio() {
            try? FileManager.default.removeItem(at: url)
            callAudio?.discard()
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    @objc private func showAbout() {
        let credits = L("""
        Dictado y reuniones 100 % en tu Mac.
        Incluye whisper.cpp y ONNX Runtime (MIT), sherpa-onnx (Apache 2.0), pyannote segmentation-3.0 \
        (MIT, © CNRS) y 3D-Speaker CAM++ (Apache 2.0). Licencias completas en ThirdPartyNotices.txt, dentro de la app.
        """, """
        Dictation and meetings, entirely on your Mac.
        Includes whisper.cpp and ONNX Runtime (MIT), sherpa-onnx (Apache 2.0), pyannote segmentation-3.0 \
        (MIT, © CNRS) and 3D-Speaker CAM++ (Apache 2.0). Full licenses in ThirdPartyNotices.txt inside the app.
        """)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string: credits, attributes: [.font: NSFont.systemFont(ofSize: 11)])
        ])
    }

    @objc private func toggleSpeakers(_ sender: NSButton) {
        SpeakerDiarizer.isEnabled = sender.state == .on
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.addItem(message)
        menu.addItem(NSMenuItem(title: L("Abrir Charlado", "Open Charlado"), action: #selector(openSetup), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Configurar permisos", "Set up permissions"), action: #selector(permissions), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Vocabulario personal…", "Personal vocabulary…"), action: #selector(editVocabulary), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(meetingItem)
        menu.addItem(callItem)
        menu.addItem(pauseItem)
        menu.addItem(markerItem)
        menu.addItem(NSMenuItem(title: L("Biblioteca de reuniones", "Meeting library"), action: #selector(openLibrary), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Conexiones MCP…", "MCP connections…"), action: #selector(openConnections), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("Copiar último dictado", "Copy last dictation"), action: #selector(copyLast), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Corregir último dictado…", "Correct last dictation…"), action: #selector(correctLast), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("Acerca de Charlado", "About Charlado"), action: #selector(showAbout), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Salir", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != nil { item.target = self }
        menu.items.last?.target = NSApp
        menu.delegate = self
        menu.autoenablesItems = false
        updateMeetingMenu()
        status.menu = menu
        registerFallback()
        openSetup()
        prepareSpeech()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSetup()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if session == nil { refreshSetup() }
    }

    @objc private func openSetup() {
        if setupWindow == nil {
            buildSetupWindow()
        }
        if session == nil { refreshSetup() }
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    /// Store screenshots: the real setup window in its ready state, without touching permissions.
    func readySetupWindow(status: String, test: String) -> NSWindow? {
        buildSetupWindow()
        setupStatus.stringValue = status
        fnStatus.stringValue = L("Fn: listo", "Fn: ready")
        testResult.stringValue = test
        return setupWindow
    }

    private func buildSetupWindow() {
        do {
            let title = NSTextField(labelWithString: "Charlado")
            title.font = .systemFont(ofSize: 38, weight: .heavy)
            title.textColor = CharladoMark.ink
            let subtitle = NSTextField(labelWithString: L("DICTADO LOCAL  /  macOS", "LOCAL DICTATION  /  macOS"))
            subtitle.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            subtitle.textColor = .secondaryLabelColor
            let brand = NSStackView(views: [title, subtitle])
            brand.orientation = .vertical
            brand.alignment = .leading
            brand.spacing = 2
            let mark = NSImageView(image: CharladoMark.image(size: 64))
            let header = NSStackView(views: [mark, brand])
            header.spacing = 12
            let instructions = NSTextField(wrappingLabelWithString:
                L("Mantén Fn mientras hablas. Suelta para pegar el texto donde está el cursor.", "Hold Fn while you speak. Release to paste the text where the cursor is."))
            instructions.font = .systemFont(ofSize: 17, weight: .medium)
            let shortcut = NSTextField(labelWithString: L("ATAJO ALTERNATIVO   ⌃ ⌥ D", "ALTERNATE SHORTCUT   ⌃ ⌥ D"))
            shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            shortcut.textColor = .secondaryLabelColor
            setupStatus.font = .systemFont(ofSize: 13, weight: .semibold)
            fnStatus.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            fnStatus.textColor = .secondaryLabelColor
            let button = NSButton(title: L("Configurar permisos", "Set up permissions"), target: self, action: #selector(permissions))
            let background = NSButton(title: L("Seguir en segundo plano", "Keep running in background"), target: self,
                                      action: #selector(hideSetup))
            background.bezelStyle = .rounded
            background.controlSize = .large
            background.bezelColor = CharladoMark.accent
            background.setAccessibilityHelp(L("Oculta la ventana y mantiene activo el atajo de dictado.", "Hides the window and keeps the dictation shortcut active."))
            let actions = NSStackView(views: [background, button])
            actions.alignment = .centerY
            actions.spacing = 12
            let divider = NSBox()
            divider.boxType = .custom
            divider.borderWidth = 0
            divider.fillColor = CharladoMark.ink
            let languageLabel = NSTextField(labelWithString: L("Idioma del dictado", "Dictation language"))
            languageLabel.font = .systemFont(ofSize: 13, weight: .medium)
            let languageRow = NSStackView(views: [languageLabel, languagePicker])
            languageRow.alignment = .centerY
            languageRow.spacing = 12
            let meetingActions = NSStackView(views: [
                meetingButton,
                NSButton(title: L("Biblioteca", "Library"), target: self, action: #selector(openLibrary)),
                NSButton(title: L("Grabar llamada…", "Record call…"), target: self, action: #selector(startCallMeeting))
            ])
            meetingActions.spacing = 12
            let speakers = NSButton(checkboxWithTitle: L("Reconocer quién habla en las reuniones", "Tell meeting speakers apart"),
                                    target: self, action: #selector(toggleSpeakers))
            speakers.state = SpeakerDiarizer.isEnabled ? .on : .off
            speakers.toolTip = L("Se hace en tu Mac. El audio se borra al terminar.", "Runs on your Mac. The audio is deleted when done.")
            speakers.isHidden = !SpeakerDiarizer.isAvailable
            let utilities = NSStackView(views: [
                NSButton(title: L("Vocabulario…", "Vocabulary…"), target: self, action: #selector(editVocabulary)),
                NSButton(title: L("Conexiones MCP…", "MCP connections…"), target: self, action: #selector(openConnections)),
                testButton
            ])
            utilities.spacing = 10
            let stack = NSStackView(views: [header, instructions, shortcut, divider, languageRow,
                                            setupStatus, fnStatus, actions, meetingActions, speakers, utilities, testResult])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 16
            stack.translatesAutoresizingMaskIntoConstraints = false

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480,
                                                      height: SpeakerDiarizer.isAvailable ? 554 : 520),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Charlado"
            window.appearance = NSAppearance(named: .aqua)
            window.backgroundColor = CharladoMark.paper
            window.delegate = self
            window.isReleasedWhenClosed = false
            if let content = window.contentView {
                content.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
                    stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
                    stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
                    mark.widthAnchor.constraint(equalToConstant: 64),
                    mark.heightAnchor.constraint(equalToConstant: 64),
                    divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
                    divider.heightAnchor.constraint(equalToConstant: 1),
                    instructions.widthAnchor.constraint(equalTo: stack.widthAnchor),
                    setupStatus.widthAnchor.constraint(equalTo: stack.widthAnchor),
                    testResult.widthAnchor.constraint(equalTo: stack.widthAnchor)
                ])
            }
            window.center()
            setupWindow = window
        }
    }

    @objc private func hideSetup() {
        setupWindow?.orderOut(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideSetup()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func menuWillOpen(_ menu: NSMenu) {
        if fnTap == nil, session == nil { refreshSetup() }
        updateMeetingMenu()
    }

    private func updateMeetingMenu() {
        let meeting = session?.isMeeting == true
        let active = meeting && session?.stopped == false
        meetingItem.title = active ? L("Terminar reunión", "End meeting") : L("Iniciar reunión", "Start meeting")
        meetingItem.isEnabled = !startingCall && (session == nil || active)
        meetingButton.title = meetingItem.title
        meetingButton.isEnabled = meetingItem.isEnabled
        callItem.isEnabled = !startingCall && session == nil
        pauseItem.title = session?.paused == true ? L("Reanudar reunión", "Resume meeting") : L("Pausar reunión", "Pause meeting")
        pauseItem.isEnabled = active
        markerItem.isEnabled = active && session?.paused == false
    }

    @objc private func toggleMeeting() {
        if let session {
            if session.isMeeting { endRecording(session) }
            return
        }
        startRecording(isTest: false, isMeeting: true)
    }

    @objc private func startCallMeeting() {
        guard session == nil, !startingCall else { return }
        guard language == .mixed ? MixedSpeech.isReady : speechLocale != nil else {
            prepareSpeech()
            return
        }
        startingCall = true
        languagePicker.isEnabled = false
        updateMeetingMenu()
        Task { @MainActor in
            defer {
                startingCall = false
                languagePicker.isEnabled = session == nil
                updateMeetingMenu()
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                        ?? content.displays.first else { throw CocoaError(.featureUnsupported) }
                let applications = content.applications.filter {
                    !$0.applicationName.isEmpty && $0.processID != ProcessInfo.processInfo.processIdentifier
                }.sorted { $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending }
                guard !applications.isEmpty else {
                    show(L("Abre primero la aplicación de la llamada", "Open the call app first"), icon: "🎙!")
                    return
                }
                let alert = NSAlert()
                alert.messageText = L("Grabar llamada", "Record call")
                alert.informativeText = L("Selecciona la aplicación de la llamada. Charlado graba su audio y tu micrófono. Avisa a los participantes antes de empezar.", "Choose the call app. Charlado records its audio and your microphone. Let participants know before you start.")
                alert.addButton(withTitle: L("Empezar", "Start"))
                alert.addButton(withTitle: L("Cancelar", "Cancel"))
                let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 28))
                picker.addItems(withTitles: applications.enumerated().map { "\($0.offset + 1). \($0.element.applicationName)" })
                alert.accessoryView = picker
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn,
                      applications.indices.contains(picker.indexOfSelectedItem) else { return }
                let source = CallAudio()
                try await source.start(display: display, application: applications[picker.indexOfSelectedItem])
                startingCall = false
                startRecording(isTest: false, isMeeting: true, callAudio: source)
                if session?.callAudio !== source { _ = await source.stop() }
            } catch {
                let failure = error as NSError
                diagnostics.error("No se pudo iniciar captura de llamada: \(failure.domain, privacy: .public) (\(failure.code))")
                show(L("No se pudo capturar la llamada. Revisa Grabación de pantalla y audio del sistema en Ajustes", "Couldn't capture the call. Check Screen & System Audio Recording in Settings"), icon: "🎙!")
            }
        }
    }

    @objc private func stopMeetingFromIndicator() {
        guard let session, session.isMeeting else { return }
        endRecording(session)
    }

    @objc private func toggleMeetingPause() {
        guard let session, session.isMeeting, !session.stopped else { return }
        if session.paused {
            do {
                try session.engine.start()
                session.resumedAt = ProcessInfo.processInfo.systemUptime
                session.paused = false
                session.callAudio?.enable(at: session.elapsed)
            } catch {
                show(L("No se pudo reanudar el micrófono", "Couldn't resume the microphone"), icon: "🎙!")
            }
        } else {
            session.elapsed = session.activeDuration
            session.paused = true
            session.engine.pause()
            session.callAudio?.pause()
        }
        updateMeetingDisplay()
        updateMeetingMenu()
    }

    @objc private func markMeeting() {
        guard let session, session.isMeeting, !session.stopped, !session.paused else { return }
        session.markers.append(session.activeDuration)
        updateMeetingDisplay()
    }

    private func updateMeetingDisplay() {
        guard let session, session.isMeeting, !session.stopped else { return }
        let duration = MeetingNote.timestamp(session.activeDuration)
        let title = session.paused ? L("Reunión en pausa", "Meeting paused") : L("Grabando reunión", "Recording meeting")
        let detail = L("\(duration) · \(session.markers.count) marcas", "\(duration) · \(session.markers.count) marks")
        indicator.showMeeting(title: title, detail: detail, paused: session.paused)
        show("\(title) · \(detail)", icon: session.paused ? "…" : "🔴")
    }

    @objc private func openLibrary() { library.open() }

    @objc private func openConnections() {
        library.open()
        library.showConnections()
    }

    @objc private func editVocabulary() {
        let alert = NSAlert()
        alert.messageText = L("Vocabulario personal", "Personal vocabulary")
        alert.informativeText = L("Escribe nombres o frases cortas separados por comas. Se guardan en este Mac.", "Enter names or short phrases separated by commas. They're stored on this Mac.")
        alert.addButton(withTitle: L("Guardar", "Save"))
        alert.addButton(withTitle: L("Cancelar", "Cancel"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 330, height: 24))
        field.placeholderString = "deploy, staging, pull request"
        field.stringValue = PersonalVocabulary.terms.joined(separator: ", ")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        PersonalVocabulary.save(field.stringValue.components(separatedBy: ","))
    }

    private func registerFallback() {
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        guard InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == 0x43484152, identifier.id == 1
            else { return OSStatus(eventNotHandledErr) }
            let app = Unmanaged<Dictation>.fromOpaque(context).takeUnretainedValue()
            app.updateShortcut(fn: nil, fallback: GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &fallbackHandler) == noErr
        else { return }
        RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey),
                            EventHotKeyID(signature: 0x43484152, id: 1),
                            GetApplicationEventTarget(), 0, &fallbackKey)
    }

    private func updateShortcut(fn: Bool?, fallback: Bool? = nil) {
        let wasDown = fnDown || fallbackDown
        if let fn, fn != fnDown {
            fnDown = fn
            fnStatus.stringValue = fn ? L("Fn: pulsación detectada", "Fn: press detected") : L("Fn: pulsación y liberación detectadas", "Fn: press and release detected")
            diagnostics.notice("Fn \(fn ? "pulsada" : "liberada", privacy: .public), ventana \(self.setupWindow?.isVisible == true ? "visible" : "oculta", privacy: .public)")
        }
        if let fallback { fallbackDown = fallback }
        let isDown = fnDown || fallbackDown
        guard wasDown != isDown else { return }
        if isDown { press() } else { release() }
    }

    @objc private func changeLanguage() {
        guard session == nil, !preparingSpeech else { return }
        let selected = DictationLanguage.available[languagePicker.indexOfSelectedItem]
        guard selected != language else { return }
        language = selected
        UserDefaults.standard.set(selected.rawValue, forKey: "dictationLanguage")
        speechLocale = nil
        preparationFailed = false
        testResult.stringValue = L("El texto de prueba aparecerá aquí.", "Your test text will appear here.")
        prepareSpeech()
    }

    private func prepareSpeech() {
        guard language != .mixed, speechLocale == nil, !preparingSpeech else {
            refreshSetup()
            return
        }
        preparingSpeech = true
        languagePicker.isEnabled = false
        preparationFailed = false
        refreshSetup()
        Task { @MainActor in
            defer {
                preparingSpeech = false
                languagePicker.isEnabled = true
                refreshSetup()
            }
            do { speechLocale = try await LocalSpeech.prepare(language) }
            catch {
                preparationFailed = true
                NSLog("Charlado: error preparando el modelo de idioma: %@", String(describing: error))
            }
        }
    }

    private func refreshSetup() {
        if preparingSpeech {
            show(L("Preparando el modelo local · \(language.title)…", "Preparing the local model · \(language.title)…"), icon: "…")
            return
        }
        if language == .mixed, !MixedSpeech.isReady {
            show(L("El modo mixto requiere whisper-cli y el modelo local. Consulta el README", "Mixed mode needs whisper-cli and the local model. See the README"), icon: "🎙!")
            return
        }
        if preparationFailed, language != .mixed {
            show(L("No se pudo preparar \(language.title). Pulsa Probar micrófono para reintentar", "Couldn't prepare \(language.title). Click Test microphone to retry"), icon: "🎙!")
            return
        }
        guard CGPreflightListenEventAccess() else {
            show(L("Fn requiere Monitorización de entrada. Puedes usar Control + Opción + D o Probar micrófono", "Fn needs Input Monitoring. You can use Control + Option + D or Test microphone"), icon: "🎙!")
            return
        }
        if fnTap == nil {
            let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: mask, callback: { _, type, event, context in
                    guard let context else { return Unmanaged.passUnretained(event) }
                    let app = Unmanaged<Dictation>.fromOpaque(context).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        DispatchQueue.main.async { app.recoverFnMonitor() }
                    } else if type == .flagsChanged {
                        let pressed = event.flags.contains(.maskSecondaryFn)
                        DispatchQueue.main.async {
                            app.updateShortcut(fn: pressed)
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()
            ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                show(L("Reabre Charlado tras habilitar Monitorización de entrada", "Reopen Charlado after enabling Input Monitoring"), icon: "🎙!")
                return
            }
            fnTap = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           SFSpeechRecognizer.authorizationStatus() == .authorized, AXIsProcessTrusted() {
            show(L("Listo en \(language.title). Mantén Fn para dictar", "Ready in \(language.title). Hold Fn to dictate"))
        } else {
            show(L("Abre Configurar permisos para completar la configuración", "Open Set up permissions to finish setup"), icon: "🎙!")
        }
    }

    private func recoverFnMonitor() {
        if fnDown {
            fnDown = false
            if !fallbackDown {
                held = false
                if let session, !session.stopped, !session.isTest, !session.isMeeting { finish(session, interrupted: true) }
            }
        }
        if let fnTap { CGEvent.tapEnable(tap: fnTap, enable: true) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session, session.isMeeting else { return .terminateNow }
        if session.stopped {
            show(L("Espera a que se guarde la reunión antes de salir", "Wait for the meeting to be saved before quitting"), icon: "…")
            return .terminateCancel
        }
        endRecording(session)
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let fallbackKey { UnregisterEventHotKey(fallbackKey) }
        if let fallbackHandler { RemoveEventHandler(fallbackHandler) }
        if let fnTap { CFMachPortInvalidate(fnTap) }
        meetingTimer?.invalidate()
        meterTimer?.invalidate()
        session?.stop()
        session?.task?.cancel()
    }

    @objc private func permissions() {
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            SFSpeechRecognizer.requestAuthorization { speech in
                DispatchQueue.main.async {
                    let accessibility = AXIsProcessTrustedWithOptions(
                        ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    )
                    if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
                    if !allowed || speech != .authorized {
                        self.show(L("Activa Micrófono y Reconocimiento de voz en Ajustes del Sistema", "Turn on Microphone and Speech Recognition in System Settings"))
                    } else if !accessibility {
                        self.show(L("Activa Charlado en Privacidad y seguridad → Accesibilidad", "Turn on Charlado in Privacy & Security → Accessibility"))
                    } else {
                        self.refreshSetup()
                    }
                }
            }
        }
    }

    @objc private func copyLast() {
        guard !lastText.isEmpty else { return }
        if copyToClipboard(lastText) { show(L("Último dictado copiado", "Last dictation copied")) }
    }

    @objc private func correctLast() {
        guard !lastText.isEmpty else {
            show(L("Todavía no hay un dictado para corregir", "There's no dictation to correct yet"))
            return
        }
        let original = lastText
        openSetup()
        guard let window = setupWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("Corregir último dictado", "Correct last dictation")
        alert.informativeText = L("Corrige el texto y cópialo. Charlado te ofrecerá guardar términos nuevos en el vocabulario.", "Fix the text and copy it. Charlado will offer to save new terms to your vocabulary.")
        alert.addButton(withTitle: L("Guardar y copiar", "Save and copy"))
        alert.addButton(withTitle: L("Cancelar", "Cancel"))
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 170))
        editor.isRichText = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.font = .systemFont(ofSize: 14)
        editor.string = original
        editor.setAccessibilityLabel(L("Texto del último dictado", "Last dictation text"))
        let scroll = NSScrollView(frame: editor.frame)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = editor
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = editor
        alert.beginSheetModal(for: window) { response in
            let corrected = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard response == .alertFirstButtonReturn, !corrected.isEmpty else { return }
            if self.lastText == original { self.lastText = corrected }
            if copyToClipboard(corrected) { self.show(L("Dictado corregido copiado", "Corrected dictation copied")) }
            DispatchQueue.main.async {
                PersonalVocabulary.offerCorrections(before: original, after: corrected, in: window) { count in
                    if count > 0 { self.show(L("Vocabulario actualizado", "Vocabulary updated")) }
                }
            }
        }
    }

    private func show(_ text: String, icon: String = "🎙") {
        let symbol: String
        switch icon {
        case "🔴": symbol = "waveform.circle.fill"
        case "…": symbol = "ellipsis.circle"
        case "🎙!": symbol = "mic.badge.exclamationmark"
        default: symbol = "mic"
        }
        status.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Charlado")
        status.button?.contentTintColor = icon == "🔴" ? .systemRed : nil
        status.button?.toolTip = text
        status.button?.setAccessibilityLabel(text)
        message.title = text
        setupStatus.stringValue = text
    }

    @objc private func testMicrophone() {
        if let session {
            if session.isTest { endRecording(session) }
        } else {
            startRecording(isTest: true)
        }
    }

    private func press() {
        guard !held else { return }
        held = true
        startRecording(isTest: false)
    }

    private func startRecording(isTest: Bool, isMeeting: Bool = false, callAudio: CallAudio? = nil) {
        guard session == nil, !startingCall else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            show(L("Falta el permiso de Micrófono", "Microphone permission is missing"), icon: "🎙!")
            return
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            show(L("Falta el permiso de Reconocimiento de voz", "Speech Recognition permission is missing"), icon: "🎙!")
            return
        }
        guard language == .mixed ? MixedSpeech.isReady : speechLocale != nil else {
            prepareSpeech()
            return
        }

        let recording = Recording(isTest: isTest, isMeeting: isMeeting, callAudio: callAudio)
        let input = recording.engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            show(L("No hay una entrada de audio disponible", "No audio input is available"), icon: "🎙!")
            return
        }

        do {
            let capture = try AudioCapture(url: recording.url, format: format)
            recording.capture = capture
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                capture.append(buffer)
            }
            do { try recording.engine.start() }
            catch {
                recording.stop()
                throw error
            }
        } catch {
            show(L("No se pudo abrir el micrófono", "Couldn't open the microphone"), icon: "🎙!")
            return
        }

        session = recording
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self, weak recording] _ in
            guard let recording, !recording.paused else { return }
            self?.indicator.updateLevel(recording.capture?.takeLevel() ?? 0)
        }
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        languagePicker.isEnabled = false
        updateMeetingMenu()
        if isMeeting {
            recording.resumedAt = ProcessInfo.processInfo.systemUptime
            recording.callAudio?.enable(at: 0)
            updateMeetingDisplay()
            meetingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.updateMeetingDisplay()
            }
            return
        }
        indicator.show(processing: false, test: isTest, fallback: fallbackDown)
        if isTest {
            testResult.stringValue = ""
            testButton.title = L("Terminar prueba", "End test")
        }
        show(isTest ? L("Grabando. Habla y pulsa Terminar prueba", "Recording. Speak, then click End test") :
             L("Grabando. Suelta el atajo para terminar", "Recording. Release the shortcut to finish"), icon: "🔴")
    }

    private func release() {
        held = false
        guard let recording = session, !recording.isTest, !recording.isMeeting else { return }
        endRecording(recording)
    }

    private func endRecording(_ recording: Recording) {
        guard !recording.stopped else { return }
        let selectedLanguage = language
        let locale = speechLocale
        let terms = PersonalVocabulary.terms
        meetingTimer?.invalidate()
        meetingTimer = nil
        meterTimer?.invalidate()
        meterTimer = nil
        recording.callAudio?.pause()
        recording.stop()
        updateMeetingMenu()
        if recording.callAudio == nil {
            switch recording.captureOutcome {
            case .empty:
                finish(recording, interrupted: false, failure: L("El micrófono no entregó audio", "The microphone didn't deliver any audio"))
                return
            case .writeFailed:
                finish(recording, interrupted: true, failure: L("Falló la grabación. Vuelve a intentar con Probar micrófono", "Recording failed. Try again with Test microphone"))
                return
            case .recorded:
                break
            }
        }
        indicator.show(processing: true)
        show(L("Procesando dictado", "Processing dictation"), icon: "…")
        recording.task = Task { @MainActor [weak self, weak recording] in
            guard let self, let recording else { return }
            do {
                func transcribe(_ url: URL) async throws -> [TranscriptSegment] {
                    if selectedLanguage == .mixed { return try await MixedSpeech.transcribe(url, terms: terms) }
                    guard let locale else { throw CocoaError(.fileNoSuchFile) }
                    return try await LocalSpeech.transcribe(url, locale: locale, terms: terms)
                }
                let callOffset = await recording.callAudio?.stop()
                var segments: [TranscriptSegment] = []
                var warnings: [String] = []
                let identifySpeakers = recording.isMeeting && SpeakerDiarizer.isEnabled && SpeakerDiarizer.isAvailable
                // Diarization reads the same temporary audio right after transcription; it's deleted afterwards.
                func speakers(_ url: URL, _ found: [TranscriptSegment], prefix: String) async -> [TranscriptSegment] {
                    guard identifySpeakers, !found.isEmpty else { return found }
                    self.show(L("Identificando quién habla… el audio se borra al terminar",
                                "Identifying who's speaking… the audio is deleted when done"), icon: "…")
                    do {
                        let turns = try await Task.detached(priority: .userInitiated) {
                            try SpeakerDiarizer.diarize(url)
                        }.value
                        return SpeakerAssignment.assign(found, turns: turns, prefix: prefix)
                    } catch {
                        warnings.append(L("No se pudo identificar a los hablantes.", "Couldn't identify the speakers."))
                        return found
                    }
                }
                if recording.captureOutcome == .recorded {
                    if recording.callAudio == nil {
                        segments = await speakers(recording.url, try await transcribe(recording.url), prefix: "P")
                    } else {
                        do {
                            segments = await speakers(recording.url, try await transcribe(recording.url), prefix: "S")
                                .map { $0.placed(after: 0, source: L("Micrófono", "Microphone")) }
                        } catch { warnings.append(L("No se pudo transcribir el micrófono.", "Couldn't transcribe the microphone.")) }
                    }
                } else {
                    warnings.append(L("No se pudo guardar el audio del micrófono.", "Couldn't save the microphone audio."))
                }
                if let call = recording.callAudio {
                    if let offset = callOffset {
                        do {
                            let remote = await speakers(call.url, try await transcribe(call.url), prefix: "R")
                                .map { $0.placed(after: offset, source: L("Llamada", "Call")) }
                            if remote.isEmpty { warnings.append(L("El audio de la llamada no produjo texto.", "The call audio produced no text.")) }
                            segments += remote
                        } catch { warnings.append(L("No se pudo transcribir el audio de la llamada.", "Couldn't transcribe the call audio.")) }
                    } else { warnings.append(L("No se capturó audio de la aplicación seleccionada.", "No audio was captured from the selected app.")) }
                    if call.incomplete { warnings.append(L("La captura de la llamada se interrumpió.", "The call capture was interrupted.")) }
                    segments.sort { $0.seconds < $1.seconds }
                }
                if recording.isMeeting { recording.discardAudio() }
                guard self.session === recording else { return }
                segments = PersonalVocabulary.apply(terms, to: segments)
                if recording.isMeeting, !segments.isEmpty {
                    var note = MeetingNote(id: UUID(), date: recording.startedAt,
                                           title: L("Reunión ", "Meeting ") + recording.startedAt.formatted(date: .abbreviated, time: .shortened),
                                           language: selectedLanguage.title, markers: recording.markers,
                                           segments: segments, notes: "",
                                           captureWarning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
                    try note.save(in: CharladoFiles.meetings)
                    self.show(L("Preparando decisiones y tareas", "Preparing decisions and tasks"), icon: "…")
                    let draft = await MeetingDraft.generate(from: segments)
                    let saved = note.location(in: CharladoFiles.meetings)
                    note = try JSONDecoder().decode(MeetingNote.self, from: Data(contentsOf: saved))
                    if note.draft == nil {
                        note.draft = draft
                        try note.save(in: CharladoFiles.meetings)
                        if FileManager.default.fileExists(atPath: note.location(in: CharladoFiles.shared).path) {
                            try note.save(in: CharladoFiles.shared)
                        }
                    }
                    self.resetRecording(recording)
                    self.show(L("Reunión guardada · audio borrado", "Meeting saved · audio deleted"))
                    self.library.open(selecting: note.id)
                    self.library.showDraft()
                } else {
                    recording.latest = segments.map(\.text).joined(separator: " ")
                    self.finish(recording, interrupted: false,
                                failure: warnings.isEmpty ? nil : warnings.joined(separator: " "))
                }
            } catch {
                guard self.session === recording else { return }
                let failure = error as NSError
                diagnostics.error("Falló el reconocimiento en \(selectedLanguage.rawValue, privacy: .public): \(failure.domain, privacy: .public) (\(failure.code))")
                self.finish(recording, interrupted: true)
            }
        }
    }

    private func resetRecording(_ recording: Recording) {
        session = nil
        meterTimer?.invalidate()
        meterTimer = nil
        meetingTimer?.invalidate()
        meetingTimer = nil
        updateMeetingMenu()
        languagePicker.isEnabled = true
        indicator.hide()
        testButton.title = L("Probar micrófono", "Test microphone")
        recording.stop()
        recording.task?.cancel()
    }

    private func finish(_ recording: Recording, interrupted: Bool, failure: String? = nil) {
        resetRecording(recording)
        let text = clean(recording.latest)
        guard !text.isEmpty else {
            let message = failure ?? (interrupted ? L("Falló la transcripción local", "Local transcription failed") :
                L("Se grabó audio, pero no se reconocieron palabras en \(language.title)", "Audio was recorded, but no words were recognized in \(language.title)"))
            diagnostics.notice("\(message, privacy: .public)")
            if recording.isTest { testResult.stringValue = message }
            show(message, icon: "🎙!")
            return
        }
        lastText = text
        if recording.isTest {
            testResult.stringValue = text
            show(interrupted ? L("Prueba interrumpida. Se recuperó texto parcial", "Test interrupted. Partial text recovered") : L("Prueba de voz completada", "Voice test complete"))
            return
        }
        guard copyToClipboard(text) else {
            show(L("Usa Copiar último dictado para recuperar el texto", "Use Copy last dictation to get the text back"), icon: "🎙!")
            return
        }
        if !interrupted, recording.destination?.requestPaste() == true {
            diagnostics.notice("Entrega: pegado solicitado")
            show(L("Pegado solicitado. El texto también está en el portapapeles", "Paste requested. The text is also on the clipboard"))
        } else {
            diagnostics.notice("Entrega: portapapeles")
            show(L("Dictado en el portapapeles. Pega con ⌘V", "Dictation on the clipboard. Paste with ⌘V"))
        }
    }
}

if CommandLine.arguments.dropFirst() == ["--check"] {
    precondition(clean("  mañana   a las tres. \n") == "Mañana a las tres.")
    precondition(clean("  ") == "")
    precondition(clean("¿Llegó Charlado?") == "¿Llegó Charlado?")
    let sample = TranscriptSegment(seconds: 0, text: "Usa github y pull request en githubdesk.")
    precondition(PersonalVocabulary.apply(["GitHub", "pull request"], to: [sample]).first?.text ==
                 "Usa GitHub y pull request en githubdesk.")
    let first = MeetingNote(id: UUID(), date: Date(), title: "Primera", language: "Español",
                            markers: [], segments: [TranscriptSegment(seconds: 4, text: "☕ La reunión de diseño"),
                                                    TranscriptSegment(seconds: 68, text: "Sin coincidencia")], notes: "")
    var second = MeetingNote(id: UUID(), date: Date(), title: "Segunda", language: "Español",
                             markers: [], segments: [], notes: "")
    second.editedTranscript = "**02:03** La REUNIÓN de diseño quedó confirmada."
    let hits = MeetingSearch.find("reunion de DISEÑO", in: [first, second])
    precondition(hits.map(\.minute) == ["00:04", "02:03"])
    precondition(hits.map(\.meetingID) == [first.id, second.id])
    precondition((first.transcriptText as NSString).substring(with: hits[0].range) == "reunión de diseño")
    precondition(MeetingSearch.find(" ", in: [first]).isEmpty)
    precondition(MeetingSearch.find("diseño sin", in: [first]).isEmpty)
    let source = TranscriptSegment(seconds: 75, text: "Ana se encarga de enviar el informe para mañana.")
    let fallback = MeetingDraft.fallback([source, TranscriptSegment(seconds: 130, text: "We agreed to ship on Friday.")])
    precondition(fallback.count == 2 && fallback[0].owner == "Ana" && fallback[0].due == "mañana")
    precondition(fallback.map(\.minute) == ["01:15", "02:10"])
    let candidate = MeetingDraft.Candidate(kind: .task, sourceIndex: 0, text: "Enviar el informe",
                                           evidence: source.text, owner: "Ana", due: "viernes")
    let point = MeetingDraft.grounded(candidate, in: [source])
    precondition(point?.owner == "Ana" && point?.due == nil && point?.minute == "01:15")
    let invented = MeetingDraft.Candidate(kind: .task, sourceIndex: 0, text: "Otro punto",
                                          evidence: "Texto ausente", owner: "", due: "")
    precondition(MeetingDraft.grounded(invented, in: [source]) == nil)
    precondition(PersonalVocabulary.suggestions(before: "Haz el the ploy mañana.",
                                                after: "Haz el deploy mañana.", existing: []) == ["deploy"])
    precondition(PersonalVocabulary.suggestions(before: "the ploy", after: "deploy", existing: ["Deploy"]).isEmpty)
    precondition(PersonalVocabulary.suggestions(before: "Revisa GitHub.", after: "Revisa github!", existing: []).isEmpty)
    precondition(PersonalVocabulary.suggestions(before: "Haz el deploy", after: "Haz el deploy mañana",
                                                existing: []).isEmpty)
    precondition(PersonalVocabulary.suggestions(before: "Haz the ploy y revisa pool request.",
                                                after: "Haz deploy y revisa pull request.",
                                                existing: []) == ["deploy", "pull"])
    try MeetingMCP.check()

    // Speakers: numbered by first appearance, assigned by overlap, split on word timings.
    let turns = [SpeakerTurn(start: 0, end: 5, speaker: 7), SpeakerTurn(start: 5, end: 10, speaker: 3),
                 SpeakerTurn(start: 10, end: 14, speaker: 7)]
    let plain = SpeakerAssignment.assign([TranscriptSegment(seconds: 0.2, text: "Hola", end: 4),
                                          TranscriptSegment(seconds: 5.5, text: "Buenas", end: 9)],
                                         turns: turns, prefix: "P")
    precondition(plain.map(\.speaker) == ["P1", "P2"])
    let words = [("Sí,", 3.0), (" claro.", 3.6), (" Yo", 5.2), (" eh", 5.6), (" lo", 6.0), (" llamo", 6.3), (" mañana.", 6.8),
                 (" Vale", 10.4)].map { TimedWord(start: $0.1, end: $0.1 + 0.35, text: $0.0) }
    let split = SpeakerAssignment.assign([TranscriptSegment(seconds: 3, text: "Sí, claro. Yo eh lo llamo mañana. Vale",
                                                            end: 10.8, words: words)], turns: turns, prefix: "S")
    precondition(split.map(\.speaker) == ["S1", "S2"] && split[1].text == "Yo eh lo llamo mañana. Vale")
    precondition(split[0].text == "Sí, claro." && split[1].seconds == 5.2)
    precondition(SpeakerAssignment.assign(plain, turns: [], prefix: "P").map(\.speaker) == ["P1", "P2"])
    let late = [("Propongo", 1.0), (" decidir.", 2.0), (" Me", 4.6), (" parece", 5.3), (" bien.", 5.8)]
        .map { TimedWord(start: $0.1, end: $0.1 + 0.3, text: $0.0) }
    let snapped = SpeakerAssignment.assign([TranscriptSegment(seconds: 1, text: "", end: 6.1, words: late)],
                                           turns: turns, prefix: "P")
    precondition(snapped.map(\.text) == ["Propongo decidir.", "Me parece bien."])
    precondition(SpeakerLabels.ordered(["R1", "P10", "P2", "S1"]) == ["P2", "P10", "R1", "S1"])

    var named = MeetingNote(id: UUID(), date: Date(), title: "Hablantes", language: "Español", markers: [],
                            segments: [TranscriptSegment(seconds: 1, text: "Yo me encargo de llamar al contador.",
                                                         speaker: "P1"),
                                       TranscriptSegment(seconds: 9, text: "Perfecto.", speaker: "P10")], notes: "")
    named.draft = "- **00:01** Llamar al contador\n  Responsable: Persona 1 · Persona 10"
    named.editedTranscript = "**00:01** **Persona 1:** Yo me encargo."
    named.rename("P1", to: "  Diana  ")
    precondition(named.speakerName("P1") == "Diana" && named.speakerName("P10") == L("Persona 10", "Person 10"))
    precondition(named.draft == "- **00:01** Llamar al contador\n  Responsable: Diana · Persona 10" || !UILanguage.isSpanish)
    precondition(named.editedTranscript == "**00:01** **Diana:** Yo me encargo." || !UILanguage.isSpanish)
    named.editedTranscript = nil
    precondition(named.transcriptText.hasPrefix("**00:01** **Diana:** Yo me encargo"))
    precondition(named.markdown.contains(L("Participantes: Diana, Persona 10", "Participants: Diana, Person 10")))
    named.rename("P1", to: "")
    precondition(named.speakerNames == nil)
    let decoded = try JSONDecoder().decode(MeetingNote.self, from: JSONEncoder().encode(named))
    precondition(decoded.segments.map(\.speaker) == ["P1", "P10"] && decoded.segments[0].words.isEmpty)
    let legacy = #"{"seconds":3,"text":"Antes","source":"Llamada"}"#
    precondition(try! JSONDecoder().decode(TranscriptSegment.self, from: Data(legacy.utf8)).speaker == nil)

    let spoken = TranscriptSegment(seconds: 61, text: "Yo me encargo de llamar al contador para mañana.", speaker: "P2")
    let own = MeetingDraft.fallback([spoken])
    precondition(own.count == 1 && own[0].owner == SpeakerLabels.defaultName("P2") && own[0].due == "mañana")
    let claimed = MeetingDraft.Candidate(kind: .task, sourceIndex: 0, text: "Llamar al contador", evidence: "llamar al contador",
                                         owner: SpeakerLabels.defaultName("P2"), due: "")
    precondition(MeetingDraft.grounded(claimed, in: [spoken])?.owner == SpeakerLabels.defaultName("P2"))
    precondition(MeetingDraft.grounded(claimed, in: [source])?.owner == nil)
    let statement = TranscriptSegment(seconds: 70, text: "Hay dos facturas pendientes.", speaker: "P2")
    let attributed = MeetingDraft.Candidate(kind: .task, sourceIndex: 0, text: "Pagar facturas", evidence: "dos facturas",
                                            owner: SpeakerLabels.defaultName("P2"), due: "")
    precondition(MeetingDraft.grounded(attributed, in: [statement])?.owner == nil)

    let pdf = MeetingPDF.data(for: named)
    precondition(pdf.starts(with: Data("%PDF".utf8)) && pdf.count > 1_000)
    print("Limpieza de texto, hablantes y acceso de reuniones verificados")
} else if CommandLine.arguments.dropFirst() == ["--draft-test"] {
    Task {
        let sample = [
            TranscriptSegment(seconds: 25, text: "Acordamos lanzar primero la versión beta."),
            TranscriptSegment(seconds: 72, text: "Ana se encarga de enviar el informe para mañana."),
            TranscriptSegment(seconds: 136, text: "Maya is responsible for updating the launch checklist by Friday."),
            TranscriptSegment(seconds: 192, text: "Tarea: revisar el tablero.")
        ]
        print(await MeetingDraft.generate(from: sample))
        exit(0)
    }
    dispatchMain()
} else if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--store-screenshots" {
    try StoreScreenshots.render(to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
                                setup: { Dictation().readySetupWindow(status: $0, test: $1) })
} else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--diarize-test" {
    // Prints RTTM lines (start, duration, speaker) so the bundled engine can be scored against a reference.
    let audio = URL(fileURLWithPath: CommandLine.arguments[2])
    let started = Date()
    let turns = try SpeakerDiarizer.diarize(audio)
    for turn in turns {
        print(String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> S%d <NA> <NA>",
                     audio.deletingPathExtension().lastPathComponent, turn.start, turn.end - turn.start, turn.speaker))
    }
    fputs(String(format: "%.2fs\n", Date().timeIntervalSince(started)), stderr)
} else if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--meeting-test",
          let language = DictationLanguage(rawValue: CommandLine.arguments[2]) {
    // Transcribes and diarizes a recording like a finished meeting and prints the transcript with speakers.
    let audio = URL(fileURLWithPath: CommandLine.arguments[3])
    Task {
        do {
            let found: [TranscriptSegment]
            if language == .mixed {
                found = try await MixedSpeech.transcribe(audio, terms: [])
            } else {
                found = try await LocalSpeech.transcribe(audio, locale: try await LocalSpeech.prepare(language))
            }
            let turns = try SpeakerDiarizer.diarize(audio)
            let note = MeetingNote(id: UUID(), date: Date(), title: "Prueba", language: language.title, markers: [],
                                   segments: SpeakerAssignment.assign(found, turns: turns, prefix: "P"), notes: "")
            print(note.transcriptText)
            exit(0)
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }
    dispatchMain()
} else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--pdf-test" {
    var sample = MeetingNote(id: UUID(), date: Date(), title: L("Reunión de cierre de mes", "Month-end meeting"),
                             language: "Español", markers: [62],
                             segments: [
                                TranscriptSegment(seconds: 4, text: "Buenos días, empecemos con las cuentas del mes.", speaker: "P1"),
                                TranscriptSegment(seconds: 21, text: "Hay dos facturas pendientes de pago.", speaker: "P2"),
                                TranscriptSegment(seconds: 62, text: "Yo me encargo de llamar al contador mañana.", speaker: "P3")
                             ], notes: L("Revisar el aumento del proveedor.", "Review the supplier increase."))
    let output = URL(fileURLWithPath: CommandLine.arguments[2])
    Task {
        let draft = await MeetingDraft.generate(from: sample.segments)
        DispatchQueue.main.async {
            sample.draft = draft
            sample.rename("P1", to: "Iván")
            sample.rename("P2", to: "Diana")
            do { try MeetingPDF.data(for: sample).write(to: output) } catch { exit(1) }
            exit(0)
        }
    }
    // dispatchMain() would drain the main queue off the main thread; AppKit text layout needs the real one.
    RunLoop.main.run()
} else if CommandLine.arguments.dropFirst() == ["--mcp"] {
    MeetingMCP.run()
} else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--iconset" {
    try CharladoMark.writeIconset(to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
} else if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--transcribe-test",
          let language = DictationLanguage(rawValue: CommandLine.arguments[2]) {
    let audio = URL(fileURLWithPath: CommandLine.arguments[3])
    Task {
        do {
            let segments: [TranscriptSegment]
            if language == .mixed {
                segments = try await MixedSpeech.transcribe(audio, terms: [])
            } else {
                let locale = try await LocalSpeech.prepare(language)
                segments = try await LocalSpeech.transcribe(audio, locale: locale)
            }
            print(clean(segments.map(\.text).joined(separator: " ")))
            exit(0)
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }
    dispatchMain()
} else {
    let application = NSApplication.shared
    let delegate = Dictation()
    application.delegate = delegate
    application.run()
}
