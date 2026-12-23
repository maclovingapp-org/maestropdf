import Foundation

/// Text formats upstream uses on Home and in Combine files (`panels::human_size`,
/// `combine_ui::ago`, `utc_stamp`).
enum HomeFormat {
    /// "512 bytes", "12.3 KB", "4.5 MB" (binary units, one decimal), as upstream shows sizes, with
    /// the decimal separator of `locale` ("4,5 MB" in Germany).
    static func size(_ bytes: UInt64, locale: Locale = .current) -> String {
        let kb: UInt64 = 1 << 10, mb: UInt64 = 1 << 20
        let one: (Double) -> String = { $0.formatted(.number.precision(.fractionLength(1)).locale(locale)) }
        if bytes >= mb { return String(localized: "\(one(Double(bytes) / Double(mb))) MB") }
        if bytes >= kb { return String(localized: "\(one(Double(bytes) / Double(kb))) KB") }
        return bytes == 1 ? String(localized: "1 byte") : String(localized: "\(bytes) bytes")
    }

    static func pages(_ n: Int) -> String {
        n == 1 ? String(localized: "1 page") : String(localized: "\(n) pages")
    }

    static func files(_ n: Int) -> String {
        n == 1 ? String(localized: "1 file") : String(localized: "\(n) files")
    }

    /// How long ago `seconds` (since 1970) was, in the words of `locale`: "5 min. ago",
    /// "yesterday"; a date after a week. the upstream app's thresholds, the system's phrasing.
    static func ago(_ seconds: Int64, now: Date = Date(), locale: Locale = .current) -> String {
        let secs = max(0, Int64(now.timeIntervalSince1970) - seconds)
        let mins = secs / 60, hours = secs / 3600, days = secs / 86_400
        if mins == 0 { return String(localized: "just now") }
        let ago: DateComponents
        if hours == 0 {
            ago = DateComponents(minute: -Int(mins))
        } else if days == 0 {
            ago = DateComponents(hour: -Int(hours))
        } else if days < 7 {
            ago = DateComponents(day: -Int(days))
        } else {
            let date = Date(timeIntervalSince1970: TimeInterval(max(0, seconds)))
            return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale))
        }
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale
        relative.dateTimeStyle = .named
        relative.unitsStyle = .short
        return relative.localizedString(from: ago)
    }

    /// "2026-10-08 14:05 UTC".
    static func utcStamp(_ seconds: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(max(0, seconds))))
    }

    /// The system region's paper for a blank PDF: US Letter in CLDR's Letter territories, A4
    /// elsewhere (`persist/paper.rs`).
    static func blankPaper(region: String? = Locale.current.region?.identifier) -> (width: Double, height: Double) {
        let letter: Set<String> = ["US", "CA", "MX", "PH", "PR", "BZ", "CL", "CO", "CR", "GT", "NI", "PA", "SV", "VE"]
        guard let region else { return (612, 792) }
        return letter.contains(region) ? (612, 792) : (595.28, 841.89)
    }
}
