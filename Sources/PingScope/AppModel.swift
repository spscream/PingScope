import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import PingScopeCore
import PingScopeProbes

@MainActor
final class AppModel: ObservableObject {
    @Published var config: AppConfig
    @Published private(set) var samplesByHost: [UUID: [Sample]] = [:]
    let charts = ChartState()
    @Published private(set) var events: [LogEvent] = []
    @Published var isRunning: Bool
    @Published var displayNow: Date
    @Published var banner: String?
    @Published var hoverDate: Date?
    @Published var plotMinX: CGFloat = 0
    @Published var plotWidth: CGFloat = 0
    @Published var sheet: EditorSheet?
    @Published var routeHost: RouteSheetHost?
    @Published private(set) var routeRows: [RouteHopRow] = []
    @Published var routeStatusMessage: String?
    @Published private(set) var routeShowsDestinationWarning = false
    @Published private(set) var resolvedTargetByHost: [UUID: String] = [:]
    @Published var groupPendingDelete: HostGroup?

    let isDemo: Bool

    private let prober: any HostProbing
    private let routeTracer: any RouteTracing
    private let configStore: ConfigStore
    private let sampleStore: SampleStore
    private var windowSamples: [Sample] = []
    private var analysisSamples: [Sample] = []
    private var scheduler: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private var didStart = false
    private var busyHosts: Set<UUID> = []
    private var bannerIsProbeError = false
    private var bannerHostID: UUID?
    private var routeTable = RouteTraceTable()
    private var routeCancelToken: RouteTraceCancelToken?
    private var routeTapTask: Task<Void, Never>?

    init(
        prober: any HostProbing = SystemProber(),
        routeTracer: any RouteTracing = SystemRouteTracer(),
        directory: URL? = nil,
        launchDemo: Bool? = nil
    ) {
        let demo = launchDemo ?? CommandLine.arguments.contains("--demo")
        let now = Date()
        self.prober = prober
        self.routeTracer = routeTracer
        self.isDemo = demo
        self.displayNow = now
        let support = directory ?? AppPaths.supportDirectory()
        self.configStore = ConfigStore(directory: support)
        self.sampleStore = SampleStore(directory: support.appendingPathComponent("samples", isDirectory: true))

        if demo {
            let made = DemoData.make(now: now)
            self.config = made.config
            self.isRunning = false
            self.banner = nil
            self.samplesByHost = [:]
            replaceSamples(made.samples)
            publishChartSnapshot(immediate: true)
            return
        }

        self.isRunning = false
        if configStore.fileExists {
            do {
                self.config = try configStore.load()
            } catch {
                self.config = AppConfig.fresh()
                self.banner = "Не удалось прочитать config.json. Показаны группы по умолчанию, файл не перезаписан."
            }
        } else {
            self.config = AppConfig.fresh()
            try? configStore.save(self.config)
        }
    }

    var windowEnd: Date { displayNow }
    var windowStart: Date { displayNow.addingTimeInterval(-config.window.seconds) }

    var hoverSummary: HoverSummary? {
        guard let hoverDate else { return nil }
        let tolerance = max(config.intervalSeconds, 0.5)
        guard let tick = Analysis.nearestTickMs(samples: windowSamples, to: hoverDate, tolerance: tolerance) else {
            return nil
        }
        let counts = Analysis.counts(groups: config.groups, samples: windowSamples, tickMs: tick)
            .filter { $0.answered > 0 }
        return HoverSummary(tick: date(fromMilliseconds: tick), counts: counts)
    }

    func stats(for hostID: UUID) -> HostStats {
        Analysis.hostStats(samplesByHost[hostID] ?? [])
    }

    func resolvedTargetSubtitle(for host: ProbeHost) -> String? {
        guard numericAddressFamily(host.address) == nil else { return nil }
        return resolvedTargetByHost[host.id]
    }

    func resolvedTargetTooltip(for host: ProbeHost) -> String {
        if let subtitle = resolvedTargetSubtitle(for: host) {
            return "\(host.displayName)\nПроба идёт на \(subtitle)"
        }
        if normalizedAddress(host.address) == nil {
            return host.displayName
        }
        return "\(host.displayName)\n\(host.address)"
    }

    func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        startClock()
        guard !isDemo else { return }
        isRunning = true
        startScheduler()
        Task { await loadRecentSamples() }
    }

    func toggleRunning() {
        guard !isDemo else { return }
        isRunning.toggle()
        if isRunning {
            displayNow = Date()
            recomputeWindow()
            startScheduler()
        } else {
            scheduler?.cancel()
            scheduler = nil
        }
    }

    func setWindow(_ window: TimeWindow) {
        config.window = window
        persistConfig()
        charts.reset()
        recomputeWindow()
        publishChartSnapshot(immediate: true)
    }

    func setInterval(_ seconds: Double) {
        config.intervalSeconds = min(max(seconds, 0.2), 60)
        persistConfig()
        recomputeWindow()
    }

    func setTimeout(_ seconds: Double) {
        config.timeoutSeconds = min(max(seconds, 0.2), 30)
        persistConfig()
    }

    func setThreshold(_ milliseconds: Double) {
        config.thresholdMs = min(max(milliseconds, 1), 60_000)
        persistConfig()
        recomputeWindow()
    }

    func setHover(date: Date, plotMinX: CGFloat, plotWidth: CGFloat) {
        hoverDate = date
        setPlot(minX: plotMinX, width: plotWidth)
    }

    func setPlot(minX: CGFloat, width: CGFloat) {
        guard width > 1 else { return }
        if abs(self.plotMinX - minX) > 0.5 || abs(self.plotWidth - width) > 0.5 {
            self.plotMinX = minX
            self.plotWidth = width
            if ChartDisplay.downsamples(window: config.window) {
                publishChartSnapshot(immediate: true)
            }
        }
    }

    func clearHover() {
        hoverDate = nil
    }

    func hostRowSingleTapped(_ host: ProbeHost) {
        guard normalizedAddress(host.address) != nil else { return }
        routeTapTask?.cancel()
        routeTapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled, let self else { return }
            self.beginRoute(host)
        }
    }

    func hostRowDoubleTapped(_ host: ProbeHost) {
        routeTapTask?.cancel()
        routeTapTask = nil
        beginEdit(host)
    }

    func beginRoute(_ host: ProbeHost) {
        routeTapTask?.cancel()
        routeTapTask = nil
        guard normalizedAddress(host.address) != nil else { return }
        sheet = nil
        closeRouteTracing()
        routeTable.reset()
        routeRows = routeTable.rowModels()
        routeShowsDestinationWarning = RouteTraceMarking.shouldWarnDestinationSilent(
            destinationEchoReceived: false
        )
        let presentation = RouteSheetHost(
            hostID: host.id,
            name: host.displayName,
            address: normalizedAddress(host.address) ?? host.address
        )
        routeHost = presentation
        if isDemo {
            routeStatusMessage = "В демо сеть не опрашивается"
            return
        }
        routeStatusMessage = nil
        let address = presentation.address
        let timeout = config.timeoutSeconds
        let tracer = routeTracer
        let segment = config.group(containing: host.id)?.segment
        routeCancelToken = tracer.start(
            address: address,
            timeout: timeout,
            segment: segment,
            nextRound: { [weak self] inFlight in
                await MainActor.run {
                    guard let self else { return [] }
                    return self.routeTable.beginRound(inFlight: inFlight)
                }
            },
            onEvent: { [weak self] event in
                Task { @MainActor in
                    self?.handleRouteEvent(event, for: host.id)
                }
            }
        )
    }

    func closeRoutePanel() {
        closeRouteTracing()
        routeHost = nil
    }

    private func closeRouteTracing() {
        routeCancelToken?.cancel()
        routeCancelToken = nil
        routeTable.reset()
        routeRows = []
        routeStatusMessage = nil
        routeShowsDestinationWarning = false
    }

    private func handleRouteEvent(_ event: RouteTraceEngineEvent, for hostID: UUID) {
        guard routeHost?.hostID == hostID else { return }
        switch event {
        case .resolvedTarget(let address):
            routeTable.noteResolvedDestination(address)
            if routeStatusMessage?.contains("имя") == true || routeStatusMessage?.contains("адрес") == true {
                routeStatusMessage = nil
            }
        case .hopResult(let hop, let result):
            routeTable.apply(hop: hop, result: result)
            refreshRoutePresentation()
        case .destinationReached(let hop):
            if let record = routeTable.hops.first(where: { $0.hop == hop }),
               let responder = record.address,
               let rtt = record.lastRTTMs,
               RouteTraceMarking.shouldFlagTTLNotApplied(
                   hop: hop,
                   responderAddress: responder,
                   rttMs: rtt,
                   destinationAddress: routeTable.resolvedDestinationAddress
               )
            {
                routeTable.clearHop(hop)
                routeStatusMessage =
                    "TTL не применён: хоп 1 ответил как цель (~\(Int(rtt)) мс). Проверьте IP_TTL / права ICMP."
                refreshRoutePresentation()
                break
            }
            routeTable.noteDestinationEcho(at: hop)
            refreshRoutePresentation()
        case .statusMessage(let message):
            routeStatusMessage = message
        }
    }

    private func refreshRoutePresentation() {
        routeRows = routeTable.rowModels()
        routeShowsDestinationWarning = RouteTraceMarking.shouldWarnDestinationSilent(
            destinationEchoReceived: routeTable.destinationEchoReceived
        )
    }

    func beginAddHost(groupID: UUID? = nil) {
        closeRoutePanel()
        routeHost = nil
        guard let group = config.groups.first(where: { $0.id == groupID }) ?? config.groups.first else {
            beginAddGroup()
            return
        }
        let used = config.groups.flatMap { $0.hosts.map(\.colorHex) }
        let probe: ProbeMethod = group.segment == .corp ? .tcp(port: 443) : .icmp
        sheet = .host(
            HostDraft(
                id: UUID(),
                groupID: group.id,
                name: "",
                address: "",
                colorHex: Palette.next(used: used),
                probe: probe,
                enabled: true,
                isNew: true
            )
        )
    }

    func beginEdit(_ host: ProbeHost) {
        closeRouteTracing()
        guard let group = config.group(containing: host.id) else { return }
        sheet = .host(
            HostDraft(
                id: host.id,
                groupID: group.id,
                name: host.name,
                address: host.address,
                colorHex: host.colorHex,
                probe: host.probe,
                enabled: host.enabled,
                isNew: false
            )
        )
    }

    func applyHost(_ draft: HostDraft) {
        let host = ProbeHost(
            id: draft.id,
            name: draft.name,
            address: draft.address,
            colorHex: AppConfig.isHexColor(draft.colorHex) ? draft.colorHex : "#888888",
            probe: draft.probe.sanitized(),
            enabled: draft.enabled
        )
        config.upsert(host: host, in: draft.groupID)
        sheet = nil
        persistConfig()
        recomputeWindow()
    }

    func deleteHost(_ hostID: UUID) {
        config.deleteHost(hostID)
        sheet = nil
        persistConfig()
        recomputeWindow()
    }

    func beginAddGroup() {
        closeRoutePanel()
        routeHost = nil
        sheet = .group(
            GroupDraft(id: UUID(), name: "", shortName: "", segment: .custom, isNew: true)
        )
    }

    func beginEditGroup(_ group: HostGroup) {
        sheet = .group(
            GroupDraft(
                id: group.id,
                name: group.name,
                shortName: group.shortName,
                segment: group.segment,
                isNew: false
            )
        )
    }

    func applyGroup(_ draft: GroupDraft) {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = name.isEmpty ? "Группа" : name
        let short = draft.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.isNew {
            config.groups.append(
                HostGroup(
                    id: draft.id,
                    name: resolved,
                    shortName: short.isEmpty ? resolved : short,
                    segment: draft.segment,
                    hosts: []
                )
            )
        } else if let index = config.groups.firstIndex(where: { $0.id == draft.id }) {
            config.groups[index].name = resolved
            config.groups[index].shortName = short.isEmpty ? resolved : short
            config.groups[index].segment = draft.segment
        }
        sheet = nil
        persistConfig()
        recomputeWindow()
    }

    func moveHosts(in groupID: UUID, from offsets: IndexSet, to destination: Int) {
        config.moveHosts(in: groupID, from: offsets, to: destination)
        persistConfig()
    }

    func moveGroup(_ groupID: UUID, direction: Int) {
        config.moveGroup(groupID, direction: direction)
        persistConfig()
    }

    func moveHost(_ hostID: UUID, toGroup groupID: UUID, before beforeID: UUID?) {
        config.moveHost(hostID, toGroup: groupID, before: beforeID)
        persistConfig()
    }

    func requestDelete(_ group: HostGroup) {
        if group.hosts.isEmpty {
            config.deleteGroup(group.id)
            persistConfig()
            recomputeWindow()
        } else {
            groupPendingDelete = group
        }
    }

    func confirmDeleteGroup() {
        guard let group = groupPendingDelete else { return }
        config.deleteGroup(group.id)
        groupPendingDelete = nil
        persistConfig()
        recomputeWindow()
    }

    func exportCSV() {
        Task { await export() }
    }

    private func export() async {
        let zone = TimeZone.current
        let rows: [Sample]
        if isDemo {
            rows = analysisSamples
        } else {
            let now = Date()
            let stored = try? await sampleStore.load(from: now.addingTimeInterval(-24 * 60 * 60), to: now.addingTimeInterval(5))
            if let stored, !stored.isEmpty {
                rows = stored
            } else {
                rows = analysisSamples
            }
        }
        let exportedEvents = Analysis.events(
            groups: config.groups,
            samples: rows,
            interval: config.intervalSeconds,
            thresholdMs: config.thresholdMs
        )
        let samplesCSV = CSVExport.samples(groups: config.groups, rows: rows, timeZone: zone)
        let incidentsCSV = CSVExport.incidents(exportedEvents, timeZone: zone)

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.title = "Экспорт CSV"
        panel.message = "Пробы записываются в выбранный файл, инциденты — рядом, с суффиксом -incidents."
        panel.nameFieldStringValue = "PingScope-\(exportStamp()).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let base = url.deletingPathExtension().lastPathComponent
        let incidentsURL = url.deletingLastPathComponent().appendingPathComponent(base + "-incidents.csv")
        do {
            try samplesCSV.write(to: url, atomically: true, encoding: .utf8)
            try incidentsCSV.write(to: incidentsURL, atomically: true, encoding: .utf8)
            bannerIsProbeError = false
            banner = "Сохранено \(rows.count) проб и \(exportedEvents.count) событий"
        } catch {
            bannerIsProbeError = false
            banner = "Не удалось сохранить CSV: \(error.localizedDescription)"
        }
    }

    private func loadRecentSamples() async {
        let now = Date()
        let from = now.addingTimeInterval(-(6 * 60 * 60))
        let to = now.addingTimeInterval(5)
        do {
            let stored = try await Task.detached(priority: .utility) { [sampleStore] in
                try await sampleStore.load(from: from, to: to)
            }.value
            if !stored.isEmpty {
                let existing = analysisSamples
                let merged = await Task.detached(priority: .utility) {
                    mergingSamples(existing, with: stored)
                }.value
                replaceSamples(merged)
            }
            try await sampleStore.prune(now: now)
            publishChartSnapshot(immediate: true)
        } catch {
            banner = "Не удалось прочитать историю проб: \(error.localizedDescription)"
            bannerIsProbeError = false
        }
    }

    private func startClock() {
        guard clockTask == nil else { return }
        clockTask = Task { @MainActor in
            while !Task.isCancelled {
                if self.isRunning && !self.isDemo {
                    self.displayNow = Date()
                    self.recomputeWindow()
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func startScheduler() {
        scheduler?.cancel()
        scheduler = Task { @MainActor in
            var next = Date()
            while !Task.isCancelled && self.isRunning {
                let interval = min(max(self.config.intervalSeconds, 0.2), 60)
                let delay = next.timeIntervalSinceNow
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                if Task.isCancelled || !self.isRunning { break }
                self.launchTick(at: Date())
                next = next.addingTimeInterval(interval)
                if next.timeIntervalSinceNow < -interval {
                    next = Date().addingTimeInterval(interval)
                }
            }
        }
    }

    private func launchTick(at tick: Date) {
        let everyone = ProbePlan.targets(in: config.groups)
        ProbeExecution.prepare(hostCount: everyone.count)
        let hosts = ProbePlan.due(in: config.groups, busy: busyHosts)
        guard !hosts.isEmpty else { return }
        let timeout = config.timeoutSeconds
        let prober = self.prober
        let tickMs = tickMilliseconds(tick)
        for host in hosts {
            busyHosts.insert(host.id)
            let address = normalizedAddress(host.address) ?? host.address
            let method = host.probe
            let hostID = host.id
            let segment = config.group(containing: hostID)?.segment
            Task { @MainActor [weak self] in
                let outcome = await prober.probe(
                    address: address,
                    method: method,
                    timeout: timeout,
                    segment: segment
                )
                guard let self else { return }
                self.busyHosts.remove(hostID)
                if let target = outcome.resolvedTarget {
                    self.resolvedTargetByHost[hostID] = target
                }
                let sample = Sample(
                    id: UUID(),
                    hostID: hostID,
                    tickMs: tickMs,
                    rttMs: outcome.rttMs,
                    status: outcome.status,
                    note: outcome.message
                )
                self.ingest([sample])
            }
        }
    }

    private func ingest(_ batch: [Sample]) {
        guard !batch.isEmpty else { return }
        var combined = analysisSamples
        combined.append(contentsOf: batch)
        if let previous = analysisSamples.last?.tickMs, let newest = batch.map(\.tickMs).min(), newest < previous {
            combined.sort { $0.tickMs < $1.tickMs }
        }
        if ChartDisplay.downsamples(window: config.window) {
            charts.ingestBatch(batch, interval: config.intervalSeconds)
        }
        replaceSamples(combined)
        Task { try? await sampleStore.append(batch) }

        for sample in batch where sample.status == .error {
            let name = config.host(id: sample.hostID)?.displayName ?? "Ресурс"
            banner = "\(name): \(sample.note ?? "ошибка пробы")"
            bannerIsProbeError = true
            bannerHostID = sample.hostID
        }
        if bannerIsProbeError,
           let bannerHostID,
           batch.contains(where: { $0.hostID == bannerHostID && ($0.status == .success || $0.status == .refused) }) {
            banner = nil
            bannerIsProbeError = false
            self.bannerHostID = nil
        }
    }

    private func replaceSamples(_ samples: [Sample]) {
        let cutoff = tickMilliseconds(Date().addingTimeInterval(-(6 * 60 * 60 + 120)))
        let trimmed = samples.filter { $0.tickMs >= cutoff }
        analysisSamples = trimmed
        recomputeWindow()
    }

    private func recomputeWindow() {
        let lookback = tickMilliseconds(windowStart.addingTimeInterval(-Analysis.baselineLookback))
        let visibleStart = tickMilliseconds(windowStart)
        let visibleEnd = tickMilliseconds(windowEnd.addingTimeInterval(1.5))
        let extended = analysisSamples.filter { $0.tickMs >= lookback && $0.tickMs <= visibleEnd }
        windowSamples = extended.filter { $0.tickMs >= visibleStart }
        samplesByHost = Dictionary(grouping: windowSamples, by: \.hostID)
        events = Analysis.events(
            groups: config.groups,
            samples: extended,
            interval: config.intervalSeconds,
            thresholdMs: config.thresholdMs
        ).filter { tickMilliseconds($0.end) >= visibleStart }
        publishChartSnapshot(immediate: false)
    }

    private func publishChartSnapshot(immediate: Bool) {
        charts.scheduleUpdate(
            groups: config.groups,
            window: config.window,
            interval: config.intervalSeconds,
            windowStart: windowStart,
            windowEnd: windowEnd,
            samplesByHost: samplesByHost,
            laneSamples: windowSamples,
            plotWidth: plotWidth,
            immediate: immediate
        )
    }

    private func persistConfig() {
        guard !isDemo else { return }
        do {
            try configStore.save(config)
        } catch {
            banner = "Не удалось сохранить настройки: \(error.localizedDescription)"
            bannerIsProbeError = false
        }
    }

    private func exportStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: Date())
    }
}
