import SwiftUI
import UIKit

struct TalkImageContent: Equatable {
    var text: String
    var paths: [String]

    static func split(_ text: String) -> TalkImageContent {
        let pattern = #"^(?:[A-Za-z]:[\\/]|/).*[\\/]uploads[\\/]([0-9]{8})[\\/]\1T[0-9]{6}Z-[0-9a-f]{8}\.(?:jpg|png|gif|webp)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return .init(text: text, paths: [])
        }
        var paths: [String] = []
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            var candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("`"), candidate.hasSuffix("`"), candidate.count > 2 {
                candidate = String(candidate.dropFirst().dropLast())
            }
            if regex.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) != nil {
                if !paths.contains(candidate) { paths.append(candidate) }
            } else {
                lines.append(line)
            }
        }
        return .init(text: paths.isEmpty ? text : lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), paths: paths)
    }
}

struct TalkSentImages: View {
    let paths: [String]
    let base: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(paths, id: \.self) { path in
                if let url = FileOpen.contentURL(base: base, path: path) {
                    HermesPicture(source: url.absoluteString, talk: true).id(url.absoluteString)
                }
            }
        }
    }
}
