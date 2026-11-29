import Foundation

/// Preferred language sent in `Accept-Language` across Spotify Web API,
/// spclient extended-metadata (`TRACK_V4`), and Pathfinder requests.
public enum MetadataLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case en = "en"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: "System"
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .ja: "日本語"
        case .ko: "한국어"
        case .en: "English"
        }
    }

    public func acceptLanguageHeader(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .system:
            Self.header(from: preferredLanguages)
        case .zhHans:
            "zh-CN,zh-Hans;q=0.9,zh;q=0.8"
        case .zhHant:
            "zh-TW,zh-Hant;q=0.9,zh-HK;q=0.8,zh;q=0.7"
        case .ja:
            "ja-JP,ja;q=0.9"
        case .ko:
            "ko-KR,ko;q=0.9"
        case .en:
            "en-US,en;q=0.9"
        }
    }

    /// Primary BCP-47 tag from the resolved `Accept-Language` header, used for
    /// compact UI labels (e.g. `"System (en-US)"`).
    public func primaryTag(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        let header = acceptLanguageHeader(preferredLanguages: preferredLanguages)
        let first = header.split(separator: ",", maxSplits: 1).first ?? Substring(header)
        let tag = first.split(separator: ";", maxSplits: 1).first ?? first
        return String(tag).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func displayLabel(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        self == .system ? "System (\(primaryTag(preferredLanguages: preferredLanguages)))" : label
    }

    private static let fallbackHeader = "en-US,en;q=0.9"

    private static func header(from preferredLanguages: [String]) -> String {
        var validInputs: [String] = []
        validInputs.reserveCapacity(3)
        for raw in preferredLanguages {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
            guard isValidTag(normalized) else { continue }
            validInputs.append(normalized)
            if validInputs.count == 3 { break }
        }

        var expanded: [String] = []
        var seen = Set<String>()
        func append(_ tag: String) {
            guard expanded.count < 6, isValidTag(tag) else { return }
            let key = tag.lowercased()
            if seen.insert(key).inserted {
                expanded.append(tag)
            }
        }

        for tag in validInputs {
            let lower = tag.lowercased()
            if lower == "zh-hans" || lower.hasPrefix("zh-hans-") {
                append("zh-CN")
                append("zh-Hans")
                append("zh")
            } else if lower == "zh-hant" || lower.hasPrefix("zh-hant-") {
                if lower.hasSuffix("-hk") || lower.hasSuffix("-mo") {
                    append("zh-HK")
                    append("zh-Hant")
                    append("zh-TW")
                    append("zh")
                } else {
                    append("zh-TW")
                    append("zh-Hant")
                    append("zh")
                }
            } else {
                append(tag)
                if let dash = tag.firstIndex(of: "-") {
                    let primary = String(tag[..<dash])
                    if !primary.isEmpty {
                        append(primary)
                    }
                }
            }
            if expanded.count >= 6 { break }
        }

        guard !expanded.isEmpty else { return fallbackHeader }
        return expanded.enumerated().map { index, tag in
            index == 0 ? tag : "\(tag);q=0.\(10 - index)"
        }.joined(separator: ",")
    }

    private static func isValidTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.count <= 35 else { return false }
        return tag.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90)      // A-Z
                || (byte >= 97 && byte <= 122) // a-z
                || (byte >= 48 && byte <= 57)  // 0-9
                || byte == 45                  // -
        }
    }
}
