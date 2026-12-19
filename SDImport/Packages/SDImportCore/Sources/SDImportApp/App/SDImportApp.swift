import AppKit
import SDImportCommerce
import SDImportCore
import SwiftUI

#if SDIMPORT_MAC_APP_STORE
@main
enum SDImportEntry {
    @MainActor static func main() async {
        if CommandLine.arguments.dropFirst().first == "--cli" {
            await CLITransport.run(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        SDImportApp.main()
    }
}
#endif

#if !SDIMPORT_MAC_APP_STORE
@main
#endif
@MainActor
struct SDImportApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel
    @StateObject private var appUpdater = AppUpdater()
    @StateObject private var purchaseManager: PurchaseManager
    @AppStorage(L10n.languagePreferenceKey) private var selectedLanguageCode = AppLanguage.system.rawValue

    private var selectedLocale: Locale {
        L10n.presentationLocale(for: AppLanguage(rawValue: selectedLanguageCode) ?? .system)
    }

    init() {
        let purchaseManager = PurchaseManager()
#if SDIMPORT_MAC_APP_STORE
        let model = ImportCLI.shared.makeModel(purchaseManager)
#else
        let model = AppModel(purchaseManager: purchaseManager)
#endif
        _model = StateObject(wrappedValue: model)
        _purchaseManager = StateObject(wrappedValue: purchaseManager)
        ApplicationLifecycleCoordinator.shared.install(
            didBecomeActive: { [weak model] in
                model?.applicationDidBecomeActive()
            },
            mainWindowWillPresent: { [weak model] in
                model?.mainWindowWillPresent()
            },
            mainWindowDidAppear: { [weak model] in
                model?.mainWindowDidAppear()
            }
        )
#if DEBUG
        if BackgroundPromptRuntimeQA.preparesApplication() {
            Task { @MainActor in
                do {
                    try await LoginItemController.live.setEnabled(false)
                    try await LoginItemController.live.setEnabled(true)
                } catch {
                    NSLog("SD Import helper runtime QA registration failed: %@", error.localizedDescription)
                }
            }
        }
        if BackgroundPromptRuntimeQA.unregistersHelper() {
            Task { @MainActor in
                try? await LoginItemController.live.setEnabled(false)
                try? BackgroundPromptRuntimeQA.clearHelperLifecycleMarker()
                NSApp.terminate(nil)
            }
        }
#endif
    }

    var body: some Scene {
        Window(AppDistribution.current.displayName, id: "main") {
            RootView(appUpdater: appUpdater)
                .environmentObject(model)
                .environmentObject(purchaseManager)
                .environment(\.locale, selectedLocale)
                .preferredColorScheme(model.themePreference.colorScheme)
                .frame(minWidth: 760, minHeight: 560)
                .background(MainWindowIdentifierView())
                .onAppear {
                    MainWindowPresentationCoordinator.shared.installWindowOpener {
                        openWindow(id: "main")
                    }
                    ApplicationLifecycleCoordinator.shared.mainWindowDidAppear()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            SidebarCommands()

            CommandGroup(replacing: .appSettings) {
                Button(L10n.tr("Settings…")) {
                    showPanel(.settings)
                }
                .keyboardShortcut(",", modifiers: [.command])
            }

            CommandGroup(after: .appInfo) {
#if SDIMPORT_DIRECT
                CheckForUpdatesView(updater: appUpdater)
#endif
            }

            CommandGroup(replacing: .newItem) {
                Button(L10n.tr("Import From Card...")) {
                    showPanel(.import)
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button(L10n.tr("Refresh History")) {
                    model.refreshHistory()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }

            CommandGroup(before: .windowArrangement) {
                Button(L10n.tr("Show \(AppDistribution.current.displayName)")) {
                    showMainWindow()
                }
            }

            CommandMenu(L10n.tr("Navigate")) {
                Button(L10n.tr("Import")) {
                    showPanel(.import)
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button(L10n.tr("History")) {
                    showPanel(.history)
                }
                .keyboardShortcut("2", modifiers: [.command])

                Button(L10n.tr("Settings")) {
                    showPanel(.settings)
                }
                .keyboardShortcut("3", modifiers: [.command])

                Divider()

                Button(L10n.tr("Next Panel")) {
                    model.selectNextPanel()
                    showMainWindow()
                }
                .keyboardShortcut(.tab, modifiers: [.control])

                Button(L10n.tr("Previous Panel")) {
                    model.selectPreviousPanel()
                    showMainWindow()
                }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            }

            CommandGroup(after: .help) {
                Button(L10n.tr("Send Feedback…")) {
                    showMainWindow()
                    model.sendFeedback()
                }

                Button(L10n.tr("Diagnostics...")) {
                    openWindow(id: "diagnostics")
                }
            }
        }

        Window(L10n.tr("Diagnostics"), id: "diagnostics") {
            DiagnosticsView()
                .environmentObject(model)
                .environment(\.locale, selectedLocale)
                .preferredColorScheme(model.themePreference.colorScheme)
                .frame(minWidth: 620, minHeight: 420)
        }
        .defaultSize(width: 720, height: 500)
    }

    private func showPanel(_ panel: SidebarItem) {
        model.selectPanel(panel)
        showMainWindow()
    }

    private func showMainWindow() {
        ApplicationLifecycleCoordinator.shared.mainWindowWillPresent()
        MainWindowPresenter.present()
    }
}

private extension AppThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}
