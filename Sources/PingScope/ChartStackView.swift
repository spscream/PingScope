import Charts
import SwiftUI
import PingScopeCore

struct ChartStackView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var charts: ChartState
    @State private var hoverToken = 0

    var body: some View {
        let domain = xDomain
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Text("Потери по группам")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, Theme.labelWidth)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                    lane(domain: domain)
                    ForEach(chartHosts, id: \.host.id) { item in
                        hostRow(item.host, domain: domain)
                    }
                    axis
                        .padding(.bottom, 6)
                }
            }
            .overlay { crosshair(in: geometry.size) }
        }
        .coordinateSpace(name: "charts")
        .background(Theme.window)
    }

    private var xDomain: ClosedRange<Date> {
        let start = charts.windowStart
        let end = charts.windowEnd
        if end > start { return start...end }
        return start...start.addingTimeInterval(1)
    }

    private var chartHosts: [(group: HostGroup, host: ProbeHost)] {
        model.config.groups.flatMap { group in
            group.hosts.compactMap { host in
                guard host.enabled, normalizedAddress(host.address) != nil else { return nil }
                return (group, host)
            }
        }
    }

    private func lane(domain: ClosedRange<Date>) -> some View {
        let groups = model.config.groups
        let spans = charts.snapshot.laneSpans
        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(groups) { group in
                    Text(group.logName)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
            .padding(.leading, 10)
            .frame(width: Theme.labelWidth)
            Chart {
                ForEach(spans) { span in
                    if let index = groups.firstIndex(where: { $0.id == span.groupID }) {
                        RectangleMark(
                            xStart: .value("Начало", span.start),
                            xEnd: .value("Конец", span.end),
                            yStart: .value("Низ", Double(index) - 0.34),
                            yEnd: .value("Верх", Double(index) + 0.34)
                        )
                        .foregroundStyle(span.kind == .down ? Theme.loss : Theme.partial)
                    }
                }
                hoverRule
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: -0.5 ... Double(max(groups.count - 1, 0)) + 0.5)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .chartPlotStyle { plot in
                plot.background(Theme.plot)
            }
            .chartOverlay { proxy in
                ChartHoverLayer(proxy: proxy, token: $hoverToken)
            }
        }
        .frame(height: CGFloat(max(groups.count, 1)) * 22 + 8)
        .padding(.bottom, 4)
    }

    private func hostRow(_ host: ProbeHost, domain: ClosedRange<Date>) -> some View {
        let data = charts.snapshot.hosts[host.id] ?? .empty
        let yDomain = data.yDomain
        let caption = data.yCaption
        let color = Color(hex: host.colorHex)
        let isEmpty = data.lossSpans.isEmpty
            && (data.usesRawSeries ? data.rawLatencySeries.isEmpty : data.rttBuckets.isEmpty)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(color)
                        .frame(width: 8, height: 8)
                    Text(host.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.label)
                        .lineLimit(1)
                }
                Text(caption)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
            }
            .padding(.leading, 10)
            .frame(width: Theme.labelWidth, alignment: .leading)
            Chart {
                ForEach(data.lossSpans) { band in
                    RectangleMark(
                        xStart: .value("Начало", band.start),
                        xEnd: .value("Конец", band.end),
                        yStart: .value("Низ", yDomain.lowerBound),
                        yEnd: .value("Верх", yDomain.upperBound)
                    )
                    .foregroundStyle(Theme.loss.opacity(0.78))
                }
                if data.usesRawSeries {
                    ForEach(data.rawLatencySeries) { segment in
                        if segment.points.count == 1, let point = segment.points.first {
                            PointMark(
                                x: .value("Время", point.time),
                                y: .value("Задержка", point.rttMs)
                            )
                            .foregroundStyle(color)
                            .symbolSize(28)
                        } else {
                            ForEach(segment.points) { point in
                                LineMark(
                                    x: .value("Время", point.time),
                                    y: .value("Задержка", point.rttMs),
                                    series: .value("Серия", segment.id)
                                )
                                .foregroundStyle(color)
                                .lineStyle(StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
                                .interpolationMethod(.linear)
                            }
                        }
                    }
                } else {
                    ForEach(data.rttBuckets) { bucket in
                        AreaMark(
                            xStart: .value("Начало", bucket.start),
                            xEnd: .value("Конец", bucket.end),
                            yStart: .value("Мин", bucket.minMs),
                            yEnd: .value("Макс", bucket.maxMs)
                        )
                        .foregroundStyle(color.opacity(0.22))
                        .interpolationMethod(.linear)
                    }
                    ForEach(data.rttAvgSeries) { segment in
                        ForEach(segment.points) { point in
                            LineMark(
                                x: .value("Время", point.time),
                                y: .value("Средн", point.rttMs),
                                series: .value("Серия", segment.id)
                            )
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
                            .interpolationMethod(.linear)
                        }
                    }
                }
                hoverRule
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: yDomain)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .chartPlotStyle { plot in
                plot.background(Theme.plot)
            }
            .chartOverlay { proxy in
                ChartHoverLayer(proxy: proxy, token: $hoverToken)
            }
            .overlay {
                if isEmpty {
                    Text("нет данных")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                }
            }
        }
        .frame(height: Theme.rowHeight)
    }

    @ChartContentBuilder
    private var hoverRule: some ChartContent {
        if let tick = model.hoverSummary?.tick {
            RuleMark(x: .value("Курсор", tick))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }

    private var axis: some View {
        let dates = Analysis.axisDates(from: charts.windowStart, to: charts.windowEnd, count: 5)
        return GeometryReader { geometry in
            let minX = model.plotMinX > 1 ? model.plotMinX : Theme.labelWidth
            let width = model.plotWidth > 1 ? model.plotWidth : max(geometry.size.width - Theme.labelWidth, 1)
            let inset = min(28, width * 0.06)
            ForEach(Array(dates.enumerated()), id: \.offset) { index, date in
                let fraction = CGFloat(index) / CGFloat(max(dates.count - 1, 1))
                Text(formatAxis(date, timeZone: .current))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .position(x: minX + inset + (width - inset * 2) * fraction, y: 9)
            }
        }
        .frame(height: 18)
    }

    @ViewBuilder
    private func crosshair(in size: CGSize) -> some View {
        if let summary = model.hoverSummary, model.plotWidth > 1 {
            let span = charts.windowEnd.timeIntervalSince(charts.windowStart)
            let fraction = span > 0 ? summary.tick.timeIntervalSince(charts.windowStart) / span : 0
            let x = model.plotMinX + model.plotWidth * CGFloat(min(max(fraction, 0), 1))
            let tooltipWidth: CGFloat = 220
            let leading = min(max(8, x + 14), max(8, size.width - tooltipWidth - 8))
            tooltip(summary)
                .frame(width: tooltipWidth, alignment: .leading)
                .position(x: leading + tooltipWidth / 2, y: 52)
                .allowsHitTesting(false)
        }
    }

    private func tooltip(_ summary: HoverSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(formatClock(summary.tick, timeZone: .current))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white)
            ForEach(summary.counts) { count in
                Text(count.failed == 0
                     ? "\(count.shortName): 0/\(count.answered)"
                     : "\(count.shortName): \(count.failed)/\(count.answered) нет ответа")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(count.failed > 0 ? Theme.loss : Theme.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )
        )
    }
}

private struct ChartHoverLayer: View {
    let proxy: ChartProxy
    @Binding var token: Int
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { geometry in
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onAppear { publish(geometry) }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        guard let anchor = proxy.plotFrame else { return }
                        let plot = geometry[anchor]
                        guard plot.width > 1 else { return }
                        let x = location.x - plot.minX
                        guard x >= 0, x <= plot.width else { return }
                        guard let date: Date = proxy.value(atX: x) else { return }
                        token += 1
                        let frame = geometry.frame(in: .named("charts"))
                        model.setHover(date: date, plotMinX: frame.minX + plot.minX, plotWidth: plot.width)
                    case .ended:
                        let snapshot = token
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            if token == snapshot {
                                model.clearHover()
                            }
                        }
                    }
                }
        }
    }

    private func publish(_ geometry: GeometryProxy) {
        guard let anchor = proxy.plotFrame else { return }
        let plot = geometry[anchor]
        let frame = geometry.frame(in: .named("charts"))
        model.setPlot(minX: frame.minX + plot.minX, width: plot.width)
    }
}