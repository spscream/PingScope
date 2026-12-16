import AppKit
import SwiftUI
import PingScopeCore

struct HostDraft {
    var id: UUID
    var groupID: UUID
    var name: String
    var address: String
    var colorHex: String
    var probe: ProbeMethod
    var enabled: Bool
    var isNew: Bool
}

struct GroupDraft {
    var id: UUID
    var name: String
    var shortName: String
    var segment: Segment
    var isNew: Bool
}

enum EditorSheet: Identifiable {
    case host(HostDraft)
    case group(GroupDraft)

    var id: String {
        switch self {
        case .host(let draft):
            return "host-\(draft.id.uuidString)"
        case .group(let draft):
            return "group-\(draft.id.uuidString)"
        }
    }
}

struct HostEditor: View {
    @State private var draft: HostDraft
    @State private var color: Color
    @State private var usesTCP: Bool
    @State private var portText: String
    @State private var validation: String?

    let groups: [HostGroup]
    var onSave: (HostDraft) -> Void
    var onDelete: () -> Void
    var onCancel: () -> Void

    init(
        draft: HostDraft,
        groups: [HostGroup],
        onSave: @escaping (HostDraft) -> Void,
        onDelete: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: draft)
        _color = State(initialValue: Color(hex: draft.colorHex))
        switch draft.probe {
        case .tcp(let port):
            _usesTCP = State(initialValue: true)
            _portText = State(initialValue: String(port))
        case .icmp:
            _usesTCP = State(initialValue: false)
            _portText = State(initialValue: "443")
        }
        self.groups = groups
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "Новый ресурс" : "Ресурс")
                .font(.headline)
            Form {
                TextField("Имя", text: $draft.name)
                TextField("Адрес или имя хоста", text: $draft.address)
                Picker("Группа", selection: $draft.groupID) {
                    ForEach(groups) { group in
                        Text(group.name).tag(group.id)
                    }
                }
                Picker("Проба", selection: $usesTCP) {
                    Text("ICMP-эхо").tag(false)
                    Text("TCP-подключение").tag(true)
                }
                if usesTCP {
                    TextField("Порт", text: $portText)
                }
                ColorPicker("Цвет", selection: $color, supportsOpacity: false)
                Toggle("Включён", isOn: $draft.enabled)
            }
            .formStyle(.grouped)
            if let validation {
                Text(validation)
                    .font(.callout)
                    .foregroundStyle(Theme.loss)
            }
            Text("Корпоративные адреса за VPN чаще отвечают на TCP, чем на ICMP.")
                .font(.caption)
                .foregroundStyle(Theme.secondary)
            HStack {
                if !draft.isNew {
                    Button("Удалить", role: .destructive, action: onDelete)
                }
                Spacer()
                Button("Отмена", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить", action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .preferredColorScheme(.dark)
    }

    private func save() {
        let address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty && normalizedAddress(address) == nil {
            validation = "Адрес может содержать только буквы, цифры и символы . : - _ [ ]"
            return
        }
        var next = draft
        next.address = address
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        next.name = name.isEmpty ? address : name
        if next.name.isEmpty { next.name = "Ресурс" }
        if usesTCP {
            let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 443
            next.probe = .tcp(port: port).sanitized()
        } else {
            next.probe = .icmp
        }
        next.colorHex = hexString(from: color)
        onSave(next)
    }
}

struct GroupEditor: View {
    @State private var draft: GroupDraft
    let onSave: (GroupDraft) -> Void
    let onCancel: () -> Void

    init(draft: GroupDraft, onSave: @escaping (GroupDraft) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: draft)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "Новая группа" : "Группа")
                .font(.headline)
            Form {
                TextField("Название", text: $draft.name)
                TextField("Короткое имя в журнале", text: $draft.shortName)
                Picker("Сегмент", selection: $draft.segment) {
                    ForEach(Segment.allCases) { segment in
                        Text(segment.title).tag(segment)
                    }
                }
            }
            .formStyle(.grouped)
            Text("Сегмент нужен журналу: по нему PingScope отличает VPN, РФ и внешние адреса.")
                .font(.caption)
                .foregroundStyle(Theme.secondary)
            HStack {
                Spacer()
                Button("Отмена", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить") { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .preferredColorScheme(.dark)
    }
}

func hexString(from color: Color) -> String {
    let converted = NSColor(color).usingColorSpace(.sRGB)
    let red = channel(converted?.redComponent ?? 0.5)
    let green = channel(converted?.greenComponent ?? 0.5)
    let blue = channel(converted?.blueComponent ?? 0.5)
    return String(format: "#%02X%02X%02X", red, green, blue)
}

private func channel(_ value: CGFloat) -> Int {
    min(255, max(0, Int((value * 255).rounded())))
}
