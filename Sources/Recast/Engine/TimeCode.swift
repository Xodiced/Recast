import Foundation

/// Times as people write them: 7.5, 1:23.5 or 1:02:03.
enum TimeCode {
    static func string(_ seconds: Double) -> String {
        let tenths = Int((max(seconds, 0) * 10).rounded())
        let (h, m, s) = (tenths / 36_000, tenths / 600 % 60, tenths / 10 % 60)
        return h > 0
            ? String(format: "%d:%02d:%02d.%d", h, m, s, tenths % 10)
            : String(format: "%d:%02d.%d", m, s, tenths % 10)
    }

    /// nil if the text isn't a time.
    static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value >= 0, value.isFinite else { return nil }
            total = total * 60 + value
        }
        return total
    }
}
