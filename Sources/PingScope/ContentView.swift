import SwiftUI
import PingScopeCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.isDemo {
                banner("Демонстрационные данные. Сеть не опрашивается, цифры вымышлены.", color: Theme.corp)
            }
            if let text = model.banner {
                banner(text, color: text.hasPrefix("Сохранено") ? Theme.segment : Theme.loss)
            }
            HStack(spacing: 0) {
                SidebarView()
                    .frame(width: 268)
                Rectangle()
                    .fill(Theme.separator)
                    .frame(width: 1)
                VStack(spacing: 0) {
                    ChartStackView()
                    Rectangle()
                        .fill(Theme.separator)
                        .frame(height: 1)
                    EventLogView()
                        .frame(height: Theme.logHeight)
                }
            }
        }
        .background(Theme.window)
        .navigationTitle("PingScope")
        .toolbar { toolbar }
        .sheet(item: $model.routeHost) { host in
            RoutePanelView(
                host: host,
                rows: model.routeRows,
                statusMessage: model.routeStatusMessage,
                showDestinationWarning: model.routeShowsDestinationWarning,
                onClose: model.closeRoutePanel
            )
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .host(let draft):
                HostEditor(
                    draft: draft,
                    groups: model.config.groups,
                    onSave: model.applyHost,
                    onDelete: { model.deleteHost(draft.id) },
                    onCancel: { model.sheet = nil }
                )
            case .group(let draft):
                GroupEditor(
                    draft: draft,
                    onSave: model.applyGroup,
                    onCancel: { model.sheet = nil }
                )
            }
        }
        .confirmationDialog(
            "Удалить группу «\(model.groupPendingDelete?.name ?? "")»?",
            isPresented: deletePresented,
            titleVisibility: .visible
        ) {
            Button("Удалить группу и ресурсы", role: .destructive) {
                model.confirmDeleteGroup()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ресурсы этой группы тоже будут удалены.")
        }
        .onAppear { model.startIfNeeded() }
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { model.groupPendingDelete != nil },
            set: { if !$0 { model.groupPendingDelete = nil } }
        )
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button(action: model.toggleRunning) {
                let looksPaused = model.isDemo || model.isRunning
                Label(
                    looksPaused ? "Пауза" : "Старт",
                    systemImage: looksPaused ? "pause.fill" : "play.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(model.isDemo)
            .keyboardShortcut(.space, modifiers: [])
            .help(model.isDemo ? "В демо-режиме сеть не опрашивается" : "Запустить или остановить опрос")

            Picker("Окно", selection: windowBinding) {
                ForEach(TimeWindow.allCases) { window in
                    Text(window.title).tag(window)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)

            Menu {
                Section("Интервал") {
                    ForEach([0.5, 1, 2, 5], id: \.self) { value in
                        Button(formatSeconds(value)) { model.setInterval(value) }
                    }
                }
                Section("Таймаут пробы · сейчас \(formatSeconds(model.config.timeoutSeconds))") {
                    ForEach([1.0, 2, 3, 5], id: \.self) { value in
                        Button(formatSeconds(value)) { model.setTimeout(value) }
                    }
                }
            } label: {
                Text("Интервал: \(formatSeconds(model.config.intervalSeconds))")
            }
            .menuStyle(.borderedButton)
            .fixedSize()
            .help("Как часто слать пробы. Таймаут одной пробы задаётся здесь же.")

            Menu {
                ForEach([100, 200, 300, 500, 1000], id: \.self) { value in
                    Button("\(value) мс") { model.setThreshold(Double(value)) }
                }
            } label: {
                Text("Порог: \(Int(model.config.thresholdMs.rounded())) мс")
            }
            .menuStyle(.borderedButton)
            .fixedSize()
            .help("Задержка выше порога попадает в журнал как всплеск")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: model.exportCSV) {
                Label("Экспорт CSV", systemImage: "square.and.arrow.down")
            }
            .help("Сохранить пробы за 24 часа и инциденты")
            Button(action: { model.beginAddHost() }) {
                Label("Ресурс", systemImage: "plus")
            }
            .help("Добавить адрес")
        }
    }

    private var windowBinding: Binding<TimeWindow> {
        Binding(
            get: { model.config.window },
            set: { model.setWindow($0) }
        )
    }

    private func banner(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.35))
    }
}
