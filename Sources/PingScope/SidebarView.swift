import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PingScopeCore

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            List {
                ForEach(model.config.groups) { group in
                    Section {
                        header(group)
                        if group.hosts.isEmpty {
                            Text("Нет ресурсов")
                                .font(.caption)
                                .foregroundStyle(Theme.secondary)
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }
                        ForEach(group.hosts) { host in
                            row(host, in: group)
                        }
                        .onMove { offsets, destination in
                            model.moveHosts(in: group.id, from: offsets, to: destination)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            VStack(alignment: .leading, spacing: 8) {
                Button(action: { model.beginAddHost() }) {
                    Label("Добавить ресурс...", systemImage: "plus")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                Button(action: model.beginAddGroup) {
                    Label("Новая группа", systemImage: "plus")
                        .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Theme.sidebar)
    }

    private func header(_ group: HostGroup) -> some View {
        HStack {
            Text(group.name.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Theme.header)
                .lineLimit(1)
            Spacer()
        }
        .padding(.top, 8)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .onDrop(of: [UTType.utf8PlainText], isTargeted: nil) { providers in
            acceptDrop(providers, groupID: group.id, before: nil)
        }
        .contextMenu {
            Button("Добавить ресурс") { model.beginAddHost(groupID: group.id) }
            Button("Изменить") { model.beginEditGroup(group) }
            Divider()
            Button("Выше") { model.moveGroup(group.id, direction: -1) }
            Button("Ниже") { model.moveGroup(group.id, direction: 1) }
            Divider()
            Button("Удалить группу", role: .destructive) { model.requestDelete(group) }
        }
    }

    private func row(_ host: ProbeHost, in group: HostGroup) -> some View {
        let stats = model.stats(for: host.id)
        let missing = normalizedAddress(host.address) == nil
        return HStack(spacing: 8) {
            Circle()
                .fill(Color(hex: host.colorHex))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.displayName)
                    .font(.system(size: 13))
                    .foregroundStyle(missing || !host.enabled ? Theme.secondary : Theme.label)
                    .lineLimit(1)
                if let resolved = model.resolvedTargetSubtitle(for: host) {
                    Text(resolved)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(statText(stats, missing: missing))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
        }
        .opacity(host.enabled ? 1 : 0.45)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help(model.resolvedTargetTooltip(for: host))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .onTapGesture(count: 2) { model.hostRowDoubleTapped(host) }
        .onTapGesture(count: 1) { model.hostRowSingleTapped(host) }
        .onDrag { NSItemProvider(object: host.id.uuidString as NSString) }
        .onDrop(of: [UTType.utf8PlainText], isTargeted: nil) { providers in
            acceptDrop(providers, groupID: group.id, before: host.id)
        }
        .contextMenu {
            Button("Маршрут") { model.beginRoute(host) }
                .disabled(missing)
            Button("Изменить") { model.beginEdit(host) }
            Button("Выше") { move(host, in: group, direction: -1) }
            Button("Ниже") { move(host, in: group, direction: 1) }
            Menu("Переместить в группу") {
                ForEach(model.config.groups) { destination in
                    Button(destination.name) {
                        model.moveHost(host.id, toGroup: destination.id, before: nil)
                    }
                    .disabled(destination.id == group.id)
                }
            }
            Divider()
            Button("Удалить", role: .destructive) { model.deleteHost(host.id) }
        }
    }

    private func statText(_ stats: HostStats, missing: Bool) -> String {
        if missing { return "не проверяется" }
        guard stats.sent > 0 else { return "—" }
        let rtt = stats.lastRTTMs.map(formatRTT) ?? "—"
        let loss = stats.lossPercent.map(formatLoss) ?? "—"
        if stats.lastStatus == .refused {
            return "\(rtt) · отказ"
        }
        return "\(rtt) · \(loss)"
    }

    private func move(_ host: ProbeHost, in group: HostGroup, direction: Int) {
        guard let index = group.hosts.firstIndex(where: { $0.id == host.id }) else { return }
        let target = index + direction
        guard group.hosts.indices.contains(target) else { return }
        if direction < 0 {
            model.moveHost(host.id, toGroup: group.id, before: group.hosts[target].id)
        } else {
            let after = target + 1
            let before = after < group.hosts.count ? group.hosts[after].id : nil
            model.moveHost(host.id, toGroup: group.id, before: before)
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider], groupID: UUID, before: UUID?) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let string = object as? NSString, let id = UUID(uuidString: string as String) else { return }
            Task { @MainActor in
                model.moveHost(id, toGroup: groupID, before: before)
            }
        }
        return true
    }
}
