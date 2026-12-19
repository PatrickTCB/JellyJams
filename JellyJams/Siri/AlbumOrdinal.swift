import Foundation

/// Turns a spoken album position — "third", "51st", "twenty-first" — into a
/// 1-based index, and picks the closest available item for it.
///
/// Pure Foundation with no platform guard on purpose: the parsing and the
/// clamping pickup are the whole spec of "play the Nth album", so they stay
/// testable on every platform (macOS included) rather than only where the
/// App Intents layer compiles. The iOS-only caller is
/// ``PlayNthAlbumIntent``.
enum AlbumOrdinal {

    /// A 1-based position parsed from spoken text, or nil when the words
    /// are not an ordinal. Accepts digit forms ("3rd", "51st", a bare "7")
    /// and English word forms ("third", "twenty-first", "one hundred and
    /// fifth"), case- and hyphen-insensitively. "latest" and "newest" read
    /// as 1: Siri can bind the latest-album phrase to this intent's
    /// free-text slot, and position 1 in premiere-date order is the latest
    /// album either way, so both routings land on the same record.
    static func parse(_ text: String) -> Int? {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return nil }
        if lowered == "latest" || lowered == "newest" { return 1 }

        // Digit forms: an optional ordinal suffix over nothing but digits.
        // The all-digits check is load-bearing — "first" ends in "st" too,
        // and must fall through to the word table below.
        let digits = lowered.replacingOccurrences(
            of: #"(st|nd|rd|th)$"#,
            with: "",
            options: .regularExpression
        )
        if !digits.isEmpty, digits.allSatisfy({ $0.isNumber }),
           let value = Int(digits), value >= 1 {
            return value
        }

        // Word forms, summed left to right: small words add, "hundred"
        // scales the running total, "thousand"/"million" bank it. Ordinal
        // and cardinal words share one table, which is what makes
        // composites like "twenty first" (20 + 1) fall out naturally.
        var total = 0
        var current = 0
        var sawWord = false
        for rawWord in lowered.replacingOccurrences(of: "-", with: " ").split(separator: " ") {
            let word = String(rawWord)
            switch word {
            case "and":
                continue
            case "hundred", "hundredth":
                current = max(current, 1) * 100
            case "thousand", "thousandth":
                total += max(current, 1) * 1_000
                current = 0
            case "million", "millionth":
                total += max(current, 1) * 1_000_000
                current = 0
            default:
                guard let value = smallWords[word] else { return nil }
                current += value
            }
            sawWord = true
        }
        guard sawWord else { return nil }
        let value = total + current
        return value >= 1 ? value : nil
    }

    /// The item at a 1-based position, clamped to the nearest end of the
    /// list: asking for the 51st album of a 2-album artist returns the 2nd.
    /// Nil for an empty list or a position below 1.
    static func pick<Element>(from items: [Element], at position: Int) -> Element? {
        guard !items.isEmpty, position >= 1 else { return nil }
        return items[min(position - 1, items.count - 1)]
    }

    /// Splits a whole request span — "third album by Architects" — into its
    /// 1-based position and the artist's name as spoken (case preserved).
    ///
    /// The marker words sit inside the span because an App Shortcut phrase
    /// can only carry one parameter, so the artist name rides in the same
    /// free-text slot as the ordinal; ``PlayNthAlbumIntent`` splits them
    /// here. Nil when the span is not an ordinal-album request.
    static func parseRequest(_ text: String) -> (position: Int, artistName: String)? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Best effort: Siri's slot segmentation can leak the phrase's fixed
        // "the" into the captured span.
        if trimmed.lowercased().hasPrefix("the ") {
            trimmed = String(trimmed.dropFirst(4))
        }
        for marker in [" album by ", " album from "] {
            guard let range = trimmed.range(of: marker, options: .caseInsensitive) else { continue }
            let ordinalText = String(trimmed[..<range.lowerBound])
            let artistName = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let position = parse(ordinalText), !artistName.isEmpty {
                return (position, artistName)
            }
        }
        return nil
    }

    /// Cardinal and ordinal words below a hundred, sharing one table so
    /// mixtures ("twenty first", "one hundred and fifth") parse additively.
    private static let smallWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
        "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50,
        "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90,
    ]
}
