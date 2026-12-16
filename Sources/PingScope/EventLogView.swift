import SwiftUI
import PingScopeCore

struct EventLogView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if model.events.isEmpty {
                    Text(emptyText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.secondary)
                } else {
                    ForEach(model.events) { event in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(event.timePrefix(timeZone: .current))
                                .foregroundStyle(Color.white.opacity(0.42))
                                .frame(width: 168, alignment: .leading)
                            Text(event.message)
                                .foregroundStyle(Theme.tone(event.tone))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.logBackground)
    }

    private var emptyText: String {
        if model.isDemo {
            return "В этом окне нет событий."
        }
        if model.isRunning {
            return "Потерь и всплесков в этом окне пока нет."
        }
        return "Проверка на паузе."
    }
}
