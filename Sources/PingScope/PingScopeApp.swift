import AppKit
import SwiftUI

@main
struct PingScopeApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.charts)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 780)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("О PingScope") {
                    NSApplication.shared.orderFrontStandardAboutPanel(nil)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Новый ресурс") { model.beginAddHost() }
                    .keyboardShortcut("n")
                Button("Новая группа") { model.beginAddGroup() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(after: .importExport) {
                Button("Экспорт CSV…") { model.exportCSV() }
                    .keyboardShortcut("e")
            }
        }
    }
}
