import AppKit

/// Renders the Mac App Store screenshots (2880×1800) from Charlado's real windows filled with sample data.
/// Run with CHARLADO_DATA_DIR pointing to an empty folder so no personal meetings are ever shown.
enum StoreScreenshots {
    private static let canvas = NSSize(width: 2880, height: 1800)

    private struct Caption {
        let title: String
        let detail: String
    }

    static func render(to directory: URL, setup: (String, String) -> NSWindow?) throws {
        guard ProcessInfo.processInfo.environment["CHARLADO_DATA_DIR"] != nil else {
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "Define CHARLADO_DATA_DIR"])
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sampleMeeting().save(in: CharladoFiles.meetings)

        guard let setupWindow = setup(L("Listo en Español. Mantén Fn para dictar", "Ready. Hold Fn to dictate"),
                                      L("Mañana revisamos el proyecto a las tres.",
                                        "Tomorrow we review the project at three.")) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let setupImage = try capture(setupWindow)
        let library = MeetingLibrary()
        library.open()
        guard let libraryWindow = NSApp.windows.first(where: { $0.title == L("Reuniones · Charlado", "Meetings · Charlado") }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        libraryWindow.setContentSize(NSSize(width: 760, height: 700))
        let libraryImage = try capture(libraryWindow)

        let shots: [(String, Caption, Caption, NSImage?)] = [
            ("1-dictado", Caption(title: "Habla. Suelta.\nYa está escrito.",
                                  detail: "Mantén Fn, dicta en español o inglés y el texto aparece donde está el cursor."),
             Caption(title: "Speak. Release.\nIt's typed.",
                     detail: "Hold Fn, dictate in Spanish or English and the text lands where your cursor is."),
             setupImage),
            ("2-en-cualquier-app", Caption(title: "Funciona en\ncualquier app.",
                                           detail: "Correo, notas, navegador o terminal. Un indicador discreto te acompaña mientras hablas."),
             Caption(title: "Works in\nany app.",
                     detail: "Mail, notes, browser or terminal. A quiet indicator stays with you while you talk."),
             nil),
            ("3-reuniones", Caption(title: "Tus reuniones,\ntranscritas.",
                                    detail: "Sabe quién dijo qué, saca decisiones y tareas con su minuto y exporta el acta en PDF."),
             Caption(title: "Your meetings,\ntranscribed.",
                     detail: "Knows who said what, pulls out decisions and tasks with timestamps and exports the minutes as PDF."),
             libraryImage),
            ("4-privado", Caption(title: "Todo se queda\nen tu Mac.",
                                  detail: "Reconocimiento de voz local. Sin cuentas, sin nube y sin recopilar datos."),
             Caption(title: "Everything stays\non your Mac.",
                     detail: "On-device speech recognition. No accounts, no cloud and no data collected."),
             setupImage)
        ]
        for (name, spanish, english, image) in shots {
            // One pass per UI language: run again with `-AppleLanguages "(en)"` for the English set.
            for (language, caption) in [("es", spanish), ("en", english)] where (language == "es") == UILanguage.isSpanish {
                let picture = image ?? dictationScene(language: language)
                try write(compose(caption, picture), to: directory.appending(path: "\(language)-\(name).png"))
            }
        }
        libraryWindow.orderOut(nil)
        setupWindow.orderOut(nil)
    }

    private static func sampleMeeting() -> MeetingNote {
        let lines: [(Double, String, String?)] = [
            (12, L("Buenos días. Revisemos el lanzamiento de la versión para Mac.", "Good morning. Let's review the Mac launch."), "P1"),
            (48, L("Acordamos publicar primero la beta con el dictado en español e inglés.", "We agreed to ship the beta first, with Spanish and English dictation."), "P2"),
            (95, L("Ana se encarga de enviar el informe de pruebas para el jueves.", "Ana will send the test report by Thursday."), "P1"),
            (141, "We agreed to update the launch checklist by Friday.", "P3"),
            (188, L("Tarea: revisar los textos de la ficha en los dos idiomas.", "Task: review the store texts in both languages."), "P2")
        ]
        var note = MeetingNote(id: UUID(), date: Date(timeIntervalSince1970: 1_795_000_000),
                               title: L("Lanzamiento de Charlado para Mac", "Charlado Mac launch"), language: L("Español", "English"),
                               markers: [48, 95],
                               segments: lines.map { TranscriptSegment(seconds: $0.0, text: $0.1, speaker: $0.2) },
                               notes: L("Beta primero. Informe el jueves. Checklist el viernes.", "Beta first. Report on Thursday. Checklist on Friday."))
        note.speakerNames = ["P1": "Ana", "P2": "Luis", "P3": "Maya"]
        note.draft = L("- Decisión (00:48): publicar primero la beta.\n- Tarea (01:35): Ana envía el informe de pruebas.", "- Decision (00:48): ship the beta first.\n- Task (01:35): Ana sends the test report.")
        return note
    }

    private static func capture(_ window: NSWindow) throws -> NSImage {
        window.orderFront(nil)
        guard let view = window.contentView else { throw CocoaError(.fileWriteUnknown) }
        view.layoutSubtreeIfNeeded()
        view.display()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: rep)
        let content = NSImage(size: view.bounds.size)
        content.addRepresentation(rep)
        return framed(content, title: window.title)
    }

    /// Adds a macOS-style title bar so the content reads as a window on the store page.
    private static func framed(_ content: NSImage, title: String) -> NSImage {
        let bar: CGFloat = 32
        let size = NSSize(width: content.size.width, height: content.size.height + bar)
        return NSImage(size: size, flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
            shape.addClip()
            CharladoMark.paper.setFill()
            rect.fill()
            NSColor(white: 0.93, alpha: 1).setFill()
            NSRect(x: 0, y: rect.height - bar, width: rect.width, height: bar).fill()
            for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 14 + CGFloat(index) * 20, y: rect.height - 22, width: 12, height: 12)).fill()
            }
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            (title as NSString).draw(in: NSRect(x: 0, y: rect.height - 24, width: rect.width, height: 18),
                                     withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                      .foregroundColor: NSColor.secondaryLabelColor,
                                                      .paragraphStyle: style])
            content.draw(in: NSRect(x: 0, y: 0, width: content.size.width, height: content.size.height))
            return true
        }
    }

    /// A text editor mid-dictation with the real recording indicator style.
    private static func dictationScene(language: String) -> NSImage {
        let text = language == "es"
            ? "Hola equipo:\n\nMañana revisamos el proyecto a las tres. Traigan las dudas sobre la beta y los textos de la ficha."
            : "Hi team,\n\nTomorrow we review the project at three. Bring your questions about the beta and the store texts."
        let editor = NSImage(size: NSSize(width: 700, height: 470), flipped: true) { rect in
            NSColor.white.setFill()
            rect.fill()
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 6
            (text as NSString).draw(in: rect.insetBy(dx: 36, dy: 34),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 22),
                                                     .foregroundColor: CharladoMark.ink,
                                                     .paragraphStyle: style])
            return true
        }
        let window = framed(editor, title: language == "es" ? "Nota nueva" : "New note")
        let indicator = indicatorImage(title: language == "es" ? "Tomando nota" : "Listening",
                                       detail: language == "es" ? "Suelta Fn para terminar" : "Release Fn to finish")
        let size = NSSize(width: window.size.width, height: window.size.height + 120)
        return NSImage(size: size, flipped: false) { _ in
            window.draw(in: NSRect(x: 0, y: 120, width: window.size.width, height: window.size.height))
            indicator.draw(in: NSRect(x: (size.width - indicator.size.width) / 2, y: 20,
                                      width: indicator.size.width, height: indicator.size.height))
            return true
        }
    }

    private static func indicatorImage(title: String, detail: String) -> NSImage {
        NSImage(size: NSSize(width: 332, height: 62), flipped: false) { rect in
            let surface = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
            CharladoMark.ink.setFill()
            surface.fill()
            CharladoMark.accent.setStroke()
            surface.stroke()
            CharladoMark.image(size: 40).draw(in: NSRect(x: 12, y: 11, width: 40, height: 40))
            (title as NSString).draw(at: NSPoint(x: 60, y: 33), withAttributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white])
            (detail as NSString).draw(at: NSPoint(x: 60, y: 15), withAttributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 0.76, alpha: 1)])
            CharladoMark.accent.setFill()
            for (index, height) in [8.0, 16, 22, 12].enumerated() {
                NSBezierPath(roundedRect: NSRect(x: 280 + Double(index) * 7, y: 31 - height / 2, width: 4, height: height),
                             xRadius: 2, yRadius: 2).fill()
            }
            return true
        }
    }

    private static func compose(_ caption: Caption, _ picture: NSImage) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width), pixelsHigh: Int(canvas.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = canvas
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        defer { NSGraphicsContext.restoreGraphicsState() }

        CharladoMark.paper.setFill()
        NSRect(origin: .zero, size: canvas).fill()
        CharladoMark.accent.setFill()
        NSRect(x: 0, y: 0, width: canvas.width, height: 28).fill()

        CharladoMark.image(size: 150).draw(in: NSRect(x: 180, y: 1350, width: 150, height: 150))
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineHeightMultiple = 0.95
        (caption.title as NSString).draw(in: NSRect(x: 180, y: 820, width: 1050, height: 480), withAttributes: [
            .font: NSFont.systemFont(ofSize: 132, weight: .heavy), .foregroundColor: CharladoMark.ink,
            .paragraphStyle: titleStyle])
        let detailStyle = NSMutableParagraphStyle()
        detailStyle.lineSpacing = 10
        (caption.detail as NSString).draw(in: NSRect(x: 184, y: 420, width: 960, height: 360), withAttributes: [
            .font: NSFont.systemFont(ofSize: 50, weight: .medium), .foregroundColor: NSColor(white: 0.32, alpha: 1),
            .paragraphStyle: detailStyle])

        let area = NSRect(x: 1320, y: 150, width: 1400, height: 1500)
        let scale = min(area.width / picture.size.width, area.height / picture.size.height)
        let size = NSSize(width: picture.size.width * scale, height: picture.size.height * scale)
        let frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                           width: size.width, height: size.height)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.28)
        shadow.shadowBlurRadius = 60
        shadow.shadowOffset = NSSize(width: 0, height: -24)
        shadow.set()
        picture.draw(in: frame)
        return rep
    }

    private static func write(_ rep: NSBitmapImageRep, to url: URL) throws {
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
    }
}
