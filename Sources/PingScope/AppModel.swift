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
    @Published private(set) var events: [LogEvent] = []
    @Published var isRunning: Bool
    @Published var displayNow: Date
    @Published var banner: String?
    @Published var hoverDate: Date?
    @Published var plotMinX: CGFloat = 0
    @Published var plotWidth: CGFloat = 0
    @Published var sheet: EditorSheet?
    @Published var groupPendingDelete: HostGroup?

    let isDemo: Bool

    private let prober: any HostProbing
    private let configStore: ConfigStore
    private let sampleStore: SampleStore
    private var windowSamples: [Sample] = []
    private var analysisSamples: [Sample] = []
    private var scheduler: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private var didStart = false
    private var inFlight = 0
    private var bannerIsProbeError = false

    init(prober: any HostProbing = SystemProber(), directory: URL? = nil, launchDemo: Bool? = nil) {
        let demo = launchDemo ?? CommandLine.arguments.contains("--demo")
        let now = Date()
        self.prober = prober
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
            .filter { $0.total > 0 }
        return HoverSummary(tick: date(fromMilliseconds: tick), counts: counts)
    }

    func stats(for hostID: UUID) -> HostStats {
        Analysis.hostStats(samplesByHost[hostID] ?? [])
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
        recomputeWindow()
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
        }
    }

    func clearHover() {
        hoverDate = nil
    }

    func beginAddHost(groupID: UUID? = nil) {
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
        do {
            let stored = try await sampleStore.load(
                from: now.addingTimeInterval(-(6 * 60 * 60)),
                to: now.addingTimeInterval(5)
            )
            if !stored.isEmpty {
                replaceSamples(stored)
            }
            try await sampleStore.prune(now: now)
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
        guard inFlight < 2 else { return }
        let hosts = ProbePlan.targets(in: config.groups)
        guard !hosts.isEmpty else { return }
        inFlight += 1
        let timeout = config.timeoutSeconds
        let prober = self.prober
        Task { @MainActor [weak self] in
            let batch = await Self.probeAll(hosts: hosts, timeout: timeout, tick: tick, prober: prober)
            self?.ingest(batch)
        }
    }

    nonisolated static func probeAll(
        hosts: [ProbeHost],
        timeout: TimeInterval,
        tick: Date,
        prober: any HostProbing
    ) async -> [Sample] {
        let tickMs = tickMilliseconds(tick)
        return await withTaskGroup(of: Sample.self) { group in
            for host in hosts {
                let address = normalizedAddress(host.address) ?? host.address
                let method = host.probe
                let hostID = host.id
                group.addTask {
                    let outcome = await prober.probe(address: address, method: method, timeout: timeout)
                    return Sample(
                        id: UUID(),
                        hostID: hostID,
                        tickMs: tickMs,
                        rttMs: outcome.rttMs,
                        status: outcome.status,
                        note: outcome.message
                    )
                }
            }
            var batch: [Sample] = []
            for await sample in group {
                batch.append(sample)
            }
            return batch
        }
    }

    private func ingest(_ batch: [Sample]) {
        inFlight = max(0, inFlight - 1)
        guard !batch.isEmpty else { return }
        var combined = analysisSamples
        combined.append(contentsOf: batch)
        if let previous = analysisSamples.last?.tickMs, let newest = batch.map(\.tickMs).min(), newest < previous {
            combined.sort { $0.tickMs < $1.tickMs }
        }
        replaceSamples(combined)
        Task { try? await sampleStore.append(batch) }

        if let problem = batch.first(where: { $0.status == .error || $0.status == .dns }) {
            let name = config.host(id: problem.hostID)?.displayName ?? "Ресурс"
            banner = "\(name): \(problem.note ?? "ошибка пробы")"
            bannerIsProbeError = true
        } else if bannerIsProbeError {
            banner = nil
            bannerIsProbeError = false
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
