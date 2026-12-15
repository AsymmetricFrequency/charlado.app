import AppKit

/// Meeting minutes as a paginated PDF: title, participants, decisions and tasks, notes, marked moments and the
/// transcript with minute and speaker. Rendered with AppKit only, so it works offline and inside the sandbox.
enum MeetingPDF {
    static func data(for note: MeetingNote) -> Data {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595, height: 842) // A4
        for edge in [\NSPrintInfo.leftMargin, \.rightMargin] { info[keyPath: edge] = 56 }
        for edge in [\NSPrintInfo.topMargin, \.bottomMargin] { info[keyPath: edge] = 60 }
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        info.isHorizontallyCentered = false

        let width = info.paperSize.width - info.leftMargin - info.rightMargin
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(document(for: note))
        view.isVerticallyResizable = true
        view.sizeToFit()
        if let container = view.textContainer {
            view.layoutManager?.ensureLayout(for: container)
            let used = view.layoutManager?.usedRect(for: container).height ?? 100
            view.setFrameSize(NSSize(width: width, height: ceil(used) + 4))
        }

        let output = NSMutableData()
        let operation = NSPrintOperation.pdfOperation(with: view, inside: view.bounds, to: output, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.run()
        return output as Data
    }

    static func document(for note: MeetingNote) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 10.5)
        func paragraph(spacing: CGFloat, before: CGFloat = 0) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = spacing
            style.paragraphSpacingBefore = before
            style.lineHeightMultiple = 1.15
            return style
        }
        func add(_ text: String, font: NSFont, color: NSColor = .black, spacing: CGFloat = 6, before: CGFloat = 0) {
            result.append(NSAttributedString(string: text + "\n", attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph(spacing: spacing, before: before)
            ]))
        }
        func heading(_ text: String) {
            add(text, font: .systemFont(ofSize: 14, weight: .bold), spacing: 6, before: 14)
        }
        /// Inline Markdown (bold minute and speaker) rendered as real bold text.
        func rich(_ line: String, spacing: CGFloat = 5) {
            let parsed = (try? AttributedString(markdown: line, options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
            let text = NSMutableAttributedString(string: String(parsed.characters))
            let whole = NSRange(location: 0, length: text.length)
            text.addAttributes([.font: body, .foregroundColor: NSColor.black,
                                .paragraphStyle: paragraph(spacing: spacing)], range: whole)
            var offset = 0
            for run in parsed.runs {
                let utf16 = String(parsed[run.range].characters).utf16.count
                if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                    text.addAttribute(.font, value: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                                      range: NSRange(location: offset, length: utf16))
                }
                offset += utf16
            }
            text.append(NSAttributedString(string: "\n", attributes: [.font: body]))
            result.append(text)
        }

        add(note.title, font: .systemFont(ofSize: 22, weight: .heavy), spacing: 4)
        add(note.date.formatted(date: .long, time: .shortened) + " · " + note.language,
            font: .systemFont(ofSize: 10), color: .darkGray, spacing: 2)
        if !note.speakers.isEmpty {
            add(L("Participantes: ", "Participants: ") + note.speakers.map(note.speakerName).joined(separator: ", "),
                font: .systemFont(ofSize: 10), color: .darkGray, spacing: 2)
        }
        if let warning = note.captureWarning {
            add(warning, font: .systemFont(ofSize: 10).withTraits(.italic), color: .darkGray, spacing: 2)
        }

        heading(L("Decisiones y tareas", "Decisions and tasks"))
        for line in (note.draft ?? MeetingDraft.empty).components(separatedBy: "\n")
            where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if line.hasPrefix("### ") {
                add(String(line.dropFirst(4)), font: .systemFont(ofSize: 11.5, weight: .semibold), spacing: 4, before: 6)
            } else {
                rich(line.hasPrefix("- ") ? "•  " + line.dropFirst(2) : "     " + line.trimmingCharacters(in: .whitespaces),
                     spacing: line.hasPrefix("- ") ? 1 : 6)
            }
        }

        let notes = note.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            heading(L("Notas", "Notes"))
            add(notes, font: body)
        }
        if !note.markers.isEmpty {
            heading(L("Momentos marcados", "Marked moments"))
            add(note.markers.map(MeetingNote.timestamp).joined(separator: " · "), font: body)
        }

        heading(L("Transcripción", "Transcript"))
        for block in note.transcriptText.components(separatedBy: "\n\n") where !block.isEmpty {
            rich(block.replacingOccurrences(of: "\n", with: " "))
        }
        return result
    }
}

private extension NSFont {
    func withTraits(_ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        NSFont(descriptor: fontDescriptor.withSymbolicTraits(traits), size: pointSize) ?? self
    }
}
