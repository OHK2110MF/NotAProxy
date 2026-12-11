import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct LightBrowserApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var browser = BrowserModel(proxy: ProxyController())

    var body: some Scene {
        Window("LightBrowser", id: "main") {
            BrowserWindow()
                .environmentObject(browser)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 1200, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { browser.newTab() }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Close Tab") { browser.closeSelectedTab() }
                    .keyboardShortcut("w", modifiers: .command)
            }
            CommandMenu("Navigate") {
                Button("Open Location…") { browser.focusAddressBarRequest += 1 }
                    .keyboardShortcut("l", modifiers: .command)
                Button("Reload Page") { browser.selectedTab?.webView.reload() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Back") { browser.selectedTab?.webView.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Forward") { browser.selectedTab?.webView.goForward() }
                    .keyboardShortcut("]", modifiers: .command)
                Divider()
                Button("Next Tab") { browser.select(offset: 1) }
                    .keyboardShortcut("}", modifiers: .command)
                Button("Previous Tab") { browser.select(offset: -1) }
                    .keyboardShortcut("{", modifiers: .command)
            }
            CommandMenu("Privacy") {
                Button("Burn Session") { browser.burnSession() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
                Divider()
                Button("Proxy Settings…") { browser.showingProxySettings = true }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
        }
    }
}
