import SwiftUI
import PingScopeCore

struct RouteSheetHost: Identifiable, Equatable {
    var hostID: UUID
    var name: String
    var address: String

    var id: UUID { hostID }
}

struct RoutePanelView: View {
    let host: RouteSheetHost
  let rows: [RouteHopRow]
    let statusMessage: String?
    let showDestinationWarning: Bool
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Маршрут")
                        .font(.headline)
                    Text("\(host.name) · \(host.address)")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                Button("Закрыть", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            if let statusMessage {
                Text(statusMessage)
                    .font(.callout)
                    .foregroundStyle(Theme.secondary)
            }
            Table(rows) {
                TableColumn("№") { row in
                    Text("\(row.record.hop)")
                        .font(.system(.body, design: .monospaced))
                }
                .width(32)
                TableColumn("IP") { row in
                    Text(row.record.address ?? "—")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(textColor(for: row))
                }
                .width(min: 120, ideal: 140)
                TableColumn("Потери") { row in
                    Text(lossText(row.record))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(textColor(for: row))
                }
                .width(64)
                TableColumn("Проб") { row in
                    Text("\(row.record.completedProbes)")
                        .font(.system(.body, design: .monospaced))
                }
                .width(40)
                TableColumn("Послед.") { row in latencyCell(row.record.lastRTTMs) }
                TableColumn("Средн.") { row in latencyCell(row.record.averageRTTMs) }
                TableColumn("Лучш.") { row in latencyCell(row.record.minRTTMs) }
                TableColumn("Худш.") { row in latencyCell(row.record.maxRTTMs) }
                TableColumn("30 проб") { row in
                    RouteSparkline(samples: row.record.sparkline)
                        .frame(width: 90, height: 22)
                }
                .width(96)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            if showDestinationWarning {
                Text("Цель ещё не ответила на ICMP. Молчание последнего хопа может быть фильтром, а не обрывом.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondary)
            }
        }
        .padding(20)
        .frame(width: 820, height: 480)
        .preferredColorScheme(.dark)
    }

    private func latencyCell(_ value: Double?) -> some View {
        Text(value.map { formatRTT($0) } ?? "—")
            .font(.system(.body, design: .monospaced))
    }

    private func lossText(_ hop: RouteHopRecord) -> String {
        guard hop.completedProbes > 0 else { return "—" }
        return formatLoss(hop.lossPercent ?? 0)
    }

    private func textColor(for row: RouteHopRow) -> Color {
        switch row.highlight {
        case .silent:
            return Theme.secondary
        case .pathBreak:
            return Theme.loss
        case .sag:
            return Theme.spike
        case .none:
            return Theme.label
        }
    }
}

private struct RouteSparkline: View {
    let samples: [RouteSparkSample]

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let successes = samples.compactMap { sample -> Double? in
                if case .rtt(let value) = sample { return value }
                return nil
            }
            let maxRTT = max(successes.max() ?? 1, 1)
            Canvas { context, size in
                let step = samples.isEmpty ? width : width / CGFloat(samples.count)
                var x: CGFloat = 0
                for sample in samples {
                    switch sample {
                    case .loss:
                        x += step
                    case .rtt(let rtt):
                        let barHeight = CGFloat(rtt / maxRTT) * (height - 2)
                        let rect = CGRect(x: x, y: height - barHeight, width: max(step - 1, 1), height: barHeight)
                        context.fill(Path(rect), with: .color(Theme.accent.opacity(0.85)))
                        x += step
                    }
                }
            }
        }
    }
}