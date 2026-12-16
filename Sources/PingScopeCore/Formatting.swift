import Foundation

private let posix = Locale(identifier: "en_US_POSIX")

public func formatDecimal(_ value: Double, digits: Int) -> String {
    String(format: "%.\(digits)f", locale: posix, value)
}

public func formatMultiplier(_ value: Double) -> String {
    "×" + formatDecimal(value, digits: 1)
}

public func formatLoss(_ percent: Double) -> String {
    formatDecimal(percent, digits: 1) + "%"
}

public func formatRTT(_ milliseconds: Double) -> String {
    "\(Int(milliseconds.rounded())) мс"
}

public func formatSeconds(_ value: Double) -> String {
    if abs(value - value.rounded()) < 0.001 {
        return "\(Int(value.rounded())) с"
    }
    return formatDecimal(value, digits: 1) + " с"
}

public func formatDuration(_ seconds: TimeInterval) -> String {
    let rounded = max(0, Int(seconds.rounded()))
    if rounded < 60 {
        return "\(rounded) с"
    }
    let minutes = rounded / 60
    let remain = rounded % 60
    if minutes < 60 {
        return remain == 0 ? "\(minutes) мин" : "\(minutes) мин \(remain) с"
    }
    let hours = minutes / 60
    let remainMinutes = minutes % 60
    return remainMinutes == 0 ? "\(hours) ч" : "\(hours) ч \(remainMinutes) мин"
}

public func formatClock(_ date: Date, timeZone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
}

public func formatAxis(_ date: Date, timeZone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
}

public func formatISO8601(_ date: Date, timeZone: TimeZone) -> String {
    let milliseconds = tickMilliseconds(date)
    let wholeSeconds = milliseconds / 1000
    let remainder = Int(milliseconds % 1000)
    let whole = Date(timeIntervalSince1970: Double(wholeSeconds))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
    let offset = timeZone.secondsFromGMT(for: whole)
    let sign = offset >= 0 ? "+" : "-"
    let absolute = abs(offset)
    let stamp = String(
        format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d",
        parts.year ?? 0,
        parts.month ?? 0,
        parts.day ?? 0,
        parts.hour ?? 0,
        parts.minute ?? 0,
        parts.second ?? 0,
        remainder
    )
    let zone = String(format: "%02d:%02d", absolute / 3600, (absolute % 3600) / 60)
    return stamp + sign + zone
}
