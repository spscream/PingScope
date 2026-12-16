import Foundation

public func csvField(_ value: String) -> String {
    var text = value
    if let first = text.first, "=+-@".contains(first) {
        text = "'" + text
    }
    if text.contains(",") || text.contains("\"") || text.contains("\n") || text.contains("\r") {
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return text
}

public enum CSVExport {
    public static func samples(groups: [HostGroup], rows: [Sample], timeZone: TimeZone) -> String {
        var known: [UUID: (host: ProbeHost, group: HostGroup)] = [:]
        for group in groups {
            for host in group.hosts {
                known[host.id] = (host, group)
            }
        }
        var lines = ["timestamp,tick_ms,group_id,group,segment,host_id,host,address,probe,status,rtt_ms,loss,note"]
        let ordered = rows.sorted { lhs, rhs in
            if lhs.tickMs != rhs.tickMs { return lhs.tickMs < rhs.tickMs }
            return lhs.hostID.uuidString < rhs.hostID.uuidString
        }
        for sample in ordered {
            let match = known[sample.hostID]
            let fields = [
                formatISO8601(sample.tick, timeZone: timeZone),
                String(sample.tickMs),
                match?.group.id.uuidString ?? "",
                csvField(match?.group.name ?? ""),
                match?.group.segment.rawValue ?? "",
                sample.hostID.uuidString,
                csvField(match?.host.displayName ?? ""),
                csvField(match?.host.address ?? ""),
                match?.host.probe.storageToken ?? "",
                sample.status.rawValue,
                sample.rttMs.map { formatDecimal($0, digits: 3) } ?? "",
                sample.status.countsAsLoss ? "1" : "0",
                csvField(sample.note ?? ""),
            ]
            lines.append(fields.joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\n") + "\n"
    }

    public static func incidents(_ events: [LogEvent], timeZone: TimeZone) -> String {
        var lines = ["kind,start,end,duration_seconds,tone,message"]
        for event in events {
            let duration = max(0, Int(event.end.timeIntervalSince(event.start).rounded()))
            let fields = [
                event.kind.rawValue,
                formatISO8601(event.start, timeZone: timeZone),
                formatISO8601(event.end, timeZone: timeZone),
                String(duration),
                event.tone.rawValue,
                csvField(event.message),
            ]
            lines.append(fields.joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\n") + "\n"
    }
}
