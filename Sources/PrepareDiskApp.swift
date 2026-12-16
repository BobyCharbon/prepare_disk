import SwiftUI

struct PrepareDiskApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Prepare Disk", id: "main") {
            RootView(model: model)
                .frame(minWidth: 960, minHeight: 640)
                .task {
                    delegate.model = model
                    await model.start()
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Rechercher des mises à jour…") { Task { await model.updater.check() } }
            }
            CommandGroup(after: .newItem) {
                Button("Actualiser tout") { Task { await model.refreshAll() } }
                    .keyboardShortcut("r")
            }
            CommandMenu("Mac branché") {
                Button("Mettre en DFU") { model.enterDFU() }.keyboardShortcut(model.settings.dfuShortcut.menu)
                Button("Redémarrer") { model.page = .dfu; Task { await model.dfu.run(.restart) } }
            }
        }

        Settings {
            SettingsView(model: model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor weak var model: AppModel?

    /// Quitter pendant l'installation d'un Mac l'interromprait.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let ports = model?.dfu.installing, !ports.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Une installation est en cours"
        alert.informativeText = "Quitter maintenant l'interromprait, et le Mac devrait tout recommencer."
        alert.addButton(withTitle: "Continuer l'installation")
        alert.addButton(withTitle: "Quitter quand même").hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}
