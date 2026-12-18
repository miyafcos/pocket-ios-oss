import Foundation

/// Recognizes an empty CLI welcome screen, never a transcript or an ambiguous
/// terminal capture. This parser has no UI or server dependencies.
struct TalkFreshStart: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case auto, plan, acceptEdits, bypass, other(String)

        init(raw: String) {
            switch raw.lowercased() {
            case "auto mode": self = .auto
            case "plan mode": self = .plan
            case "accept edits": self = .acceptEdits
            case "bypass permissions": self = .bypass
            default: self = .other(raw)
            }
        }

        var label: String {
            switch self {
            case .auto: "自動モード"
            case .plan: "計画モード"
            case .acceptEdits: "編集の自動承認"
            case .bypass: "確認なし"
            case .other(let raw): raw
            }
        }
    }

    let product: String
    let version: String
    let model: String
    let effort: String?
    let plan: String?
    let folder: String
    let mode: Mode?
    let awaitingInput: Bool
    let notices: [String]

    var mark: String { product == "Codex" ? "CX" : "CC" }

    static func parse(lines: [String], agent: String?) -> TalkFreshStart? {
        let clean = lines.map {
            $0.replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch agent?.lowercased() {
        case "claude": return claudeAnyWidth(clean)
        case "codex": return codex(clean)
        case nil, "": return claudeAnyWidth(clean) ?? codex(clean)
        default: return nil
        }
    }

    private static func claudeAnyWidth(_ lines: [String]) -> TalkFreshStart? {
        claude(lines) ?? unwrappedClaudeBanner(lines).flatMap(claude)
    }

    /// A narrow pane (about 30 columns, seen 2026-12-10) breaks the banner
    /// into "Claude Code" / "v2.1.341" and spreads the model line over the
    /// logo rows. Rebuild the one-line banner and model line, keep the rest.
    private static func unwrappedClaudeBanner(_ lines: [String]) -> [String]? {
        guard let title = lines.indices.first(where: { stripDecoration(lines[$0]) == "Claude Code" }),
              let versionIndex = nextNonempty(lines, after: title),
              let version = captures(#"^v([0-9]+(?:\.[0-9]+)*(?:[-+][A-Za-z0-9._-]+)?)$"#,
                                     in: stripDecoration(lines[versionIndex]))?.first,
              let folderIndex = lines.indices.first(where: { $0 > versionIndex && path(stripDecoration(lines[$0])) }),
              folderIndex - versionIndex <= 6 else { return nil }
        let header = lines[(versionIndex + 1)..<folderIndex].map { stripDecoration($0) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !header.isEmpty, !conversation(header) else { return nil }
        var modelLine = header
        if let range = header.range(of: " with ") {
            let model = String(header[..<range.lowerBound])
            let effort = header[range.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            // "mediu\u{2026}" is a cut word, not an effort level.
            modelLine = effort.isEmpty || effort.hasSuffix("\u{2026}") ? model : "\(model) with \(effort) effort"
        }
        return Array(lines[..<title]) + ["Claude Code v\(version)", modelLine] + Array(lines[folderIndex...])
    }

    private static func claude(_ lines: [String]) -> TalkFreshStart? {
        guard let banner = lines.indices.first(where: {
            captures(#"^Claude Code v([0-9]+(?:\.[0-9]+)*(?:[-+][A-Za-z0-9._-]+)?)\b"#,
                     in: stripDecoration(lines[$0])) != nil
        }), let version = captures(#"^Claude Code v([0-9]+(?:\.[0-9]+)*(?:[-+][A-Za-z0-9._-]+)?)\b"#,
                                   in: stripDecoration(lines[banner]))?.first,
              let modelIndex = nextNonempty(lines, after: banner),
              let folderIndex = nextNonempty(lines, after: modelIndex) else { return nil }

        let modelLine = stripDecoration(lines[modelIndex])
        guard !modelLine.isEmpty, !conversation(modelLine), !rule(lines[modelIndex]) else { return nil }
        let parts = modelLine.components(separatedBy: " · ")
        let modelAndEffort = parts[0]
        let spec = captures(#"^(.+?) with (\S+) effort$"#, in: modelAndEffort)
        let model = spec?.first ?? modelAndEffort
        let effort = spec?.last
        let plan = parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : nil

        var folder = stripDecoration(lines[folderIndex])
        guard path(folder) else { return nil }
        var end = folderIndex + 1
        // A narrow terminal wraps paths without inserting a separator.
        while end < lines.count, !lines[end].isEmpty, !rule(lines[end]) {
            let continuation = stripDecoration(lines[end])
            guard !continuation.isEmpty,
                  !continuation.contains(where: \.isWhitespace),
                  continuation.range(of: #"^[⎿●❯※⚠✻✢✳✶✽·›>]"#, options: .regularExpression) == nil else { break }
            folder += continuation
            end += 1
        }

        guard let prompt = lines.indices.first(where: { index in
            index >= end && index + 2 < lines.count && rule(lines[index])
                && lines[index + 1].hasPrefix("❯") && rule(lines[index + 2])
        }) else { return nil }
        let middle = Array(lines[end..<prompt])
        guard !middle.contains(where: conversation) else { return nil }
        // Startup hook output (the "⎿ SessionStart" line and what follows it
        // up to a blank row) is the PC's housekeeping, not a seat notice.
        var inHook = false
        let notices = Array(middle.filter { line in
            if line.hasPrefix("⎿"), !conversation(line) { inHook = true }
            else if line.isEmpty { inHook = false }
            return !inHook && !line.isEmpty && !rule(line) && !busy(line)
        }.prefix(3))
        let mode = lines.dropFirst(prompt + 3).compactMap {
            captures(#"⏵⏵\s+(.+?)\s+on\b"#, in: $0)?.first.map { Mode(raw: $0) }
        }.first
        return TalkFreshStart(product: "Claude Code", version: version, model: model,
                              effort: effort, plan: plan, folder: folder, mode: mode,
                              awaitingInput: !lines.contains(where: busy), notices: notices)
    }

    private static func codex(_ lines: [String]) -> TalkFreshStart? {
        let bannerPattern = #"^>_ OpenAI Codex \(v([0-9]+(?:\.[0-9]+)*(?:[-+][A-Za-z0-9._-]+)?)\)$"#
        guard let banner = lines.indices.first(where: {
            captures(bannerPattern, in: stripDecoration(lines[$0], bothEnds: true)) != nil
        }), let version = captures(bannerPattern, in: stripDecoration(lines[banner], bothEnds: true))?.first,
              let prompt = lines.indices.last(where: { $0 > banner && lines[$0].hasPrefix("›") }) else { return nil }
        // Codex up to 0.16x framed the header in a box; 0.172 prints it bare.
        let boxed = banner > 0 && lines[banner - 1].hasPrefix("╭") && lines[banner - 1].hasSuffix("╮")
        var bodyStart = banner + 1
        // Half a frame is a capture cut mid-box, not the bare 0.172 header.
        guard boxed || !lines[(banner + 1)..<prompt].contains(where: { $0.hasPrefix("│") || $0.hasPrefix("╰") }) else { return nil }
        if boxed {
            guard let bottom = lines.indices.first(where: { $0 > banner && $0 < prompt && lines[$0].hasPrefix("╰") && lines[$0].hasSuffix("╯") }),
                  lines[banner..<bottom].allSatisfy({ $0.hasPrefix("│") && $0.hasSuffix("│") }) else { return nil }
            bodyStart = bottom + 1
        }
        let header = lines[(banner + 1)..<(boxed ? bodyStart - 1 : prompt)].map { stripDecoration($0, bothEnds: true) }
        let middle = Array(lines[bodyStart..<prompt])
        // Codex has no Claude-style conversation bullets: its turns start with
        // these marks, and any of them means this is not an empty seat.
        guard !middle.contains(where: { $0.range(of: #"^[•└›■]"#, options: .regularExpression) != nil }) else { return nil }
        let statusBar = lines.dropFirst(prompt + 1).first { $0.hasPrefix("Context ") }?
            .components(separatedBy: " · ") ?? []

        var rawModel = header.first(where: { $0.hasPrefix("model:") }).map {
            String($0.dropFirst("model:".count)).components(separatedBy: "/model to change")[0]
                .trimmingCharacters(in: .whitespaces)
        } ?? (statusBar.count > 1 ? statusBar[1] : "")
        rawModel = rawModel.trimmingCharacters(in: .whitespaces)
        let words = rawModel.split(whereSeparator: \.isWhitespace).map(String.init)
        let efforts = ["minimal", "low", "medium", "high", "xhigh", "max", "none", "default"]
        let effortWord = words.count > 1 ? words.last.flatMap { efforts.contains($0) ? $0 : nil } : nil
        let model = effortWord == nil ? rawModel : words.dropLast().joined(separator: " ")
        let effort = effortWord == "default" ? nil : effortWord
        let folder = header.first(where: { $0.hasPrefix("directory:") }).map {
            String($0.dropFirst("directory:".count)).trimmingCharacters(in: .whitespaces)
        } ?? header.first(where: path) ?? (statusBar.count > 2 && path(statusBar[2]) ? statusBar[2] : "")
        guard path(folder) else { return nil }
        if boxed {
            guard !model.isEmpty, middle.allSatisfy({ $0.isEmpty || busy($0) ||
                $0.range(of: #"^(?:Tip|Note|Warning):"#, options: [.regularExpression, .caseInsensitive]) != nil
            }) else { return nil }
        } else {
            // Bare header: only the folder, its fields and Codex's own notes.
            var inNote = false
            for line in header where !line.isEmpty && !path(line) {
                if line.range(of: #"^(?:model|directory|permissions|approval|sandbox):"#, options: .regularExpression) != nil {
                    inNote = false
                } else if line.range(of: #"^(?:Tip|Note|Warning|⚠)"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    inNote = true
                } else if !inNote && !busy(line) {
                    return nil
                }
            }
        }
        let permissions = header.first { $0.hasPrefix("permissions:") }
            .map { String($0.dropFirst("permissions:".count)).trimmingCharacters(in: .whitespaces) }
        let mode: Mode? = permissions.map {
            $0.range(of: #"YOLO|full access|danger"#, options: [.regularExpression, .caseInsensitive]) != nil
                ? .bypass : .other($0)
        }
        // Tips advertise other apps; only warnings and notes are worth a line.
        let notices = Array((header + middle.map { stripDecoration($0, bothEnds: true) }).filter {
            $0.range(of: #"^(?:Note|Warning|⚠)"#, options: [.regularExpression, .caseInsensitive]) != nil && !busy($0)
        }.prefix(3))
        return TalkFreshStart(product: "Codex", version: version, model: model, effort: effort,
                              plan: nil, folder: folder, mode: mode,
                              awaitingInput: !lines.contains(where: busy), notices: notices)
    }

    private static func nextNonempty(_ lines: [String], after index: Int) -> Int? {
        lines.indices.first { $0 > index && !stripDecoration(lines[$0]).isEmpty }
    }

    private static func stripDecoration(_ line: String, bothEnds: Bool = false) -> String {
        func decoration(_ scalar: Unicode.Scalar) -> Bool {
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || (0x2500...0x259F).contains(scalar.value)
        }
        var scalars = Array(line.unicodeScalars)
        while scalars.first.map(decoration) == true { scalars.removeFirst() }
        if bothEnds { while scalars.last.map(decoration) == true { scalars.removeLast() } }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    private static func path(_ line: String) -> Bool {
        line.range(of: #"^(?:[A-Za-z]:|[\\/~])"#, options: .regularExpression) != nil
    }

    private static func rule(_ line: String) -> Bool {
        line.count >= 3 && line.allSatisfy { $0 == "─" || $0.isWhitespace }
    }

    private static func conversation(_ line: String) -> Bool {
        // A SessionStart hook reports under the banner before any turn.
        if line.hasPrefix("⎿"), line.range(of: #"SessionStart|hook"#, options: .regularExpression) != nil { return false }
        return line.hasPrefix("●") || line.hasPrefix("⎿")
            || line.range(of: #"^❯\s+\S"#, options: .regularExpression) != nil
    }

    private static func busy(_ line: String) -> Bool {
        line.range(of: #"esc to interrupt|Working\s*\(\d+[sm]|[·✢✳✶✻✽].*(?:…|\.{3}).*\(\d+[sm]|Running\s+\d+\s+commands"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
}
