import LightBrowserCore
import SwiftUI
import WebKit

struct BrowserWindow: View {
    @EnvironmentObject private var browser: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
            Divider()
            if let tab = browser.selectedTab {
                BrowserToolbar(tab: tab)
                ProgressLine(tab: tab)
                Divider()
                if let message = browser.proxy.engineError ?? browser.proxy.loadMessage {
                    Banner(text: message)
                }
                ZStack(alignment: .bottom) {
                    WebViewHost(webView: tab.webView)
                        .id(tab.id)
                    if let error = tab.lastError {
                        Banner(text: error)
                    }
                }
            }
        }
        .sheet(isPresented: $browser.showingProxySettings) {
            ProxySettingsView(controller: browser.proxy)
        }
        .navigationTitle(browser.selectedTab?.title ?? "LightBrowser")
    }
}

/// Hosts the selected tab's WKWebView.
struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct TabStrip: View {
    @EnvironmentObject private var browser: BrowserModel

    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(browser.tabs) { tab in
                        TabChip(tab: tab, isSelected: tab.id == browser.selectedTab?.id)
                    }
                }
                .padding(.horizontal, 6)
            }
            Button {
                browser.newTab()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New Tab (⌘T)")
            .padding(.trailing, 8)
        }
        .frame(height: 32)
        .background(.bar)
    }
}

struct TabChip: View {
    @EnvironmentObject private var browser: BrowserModel
    @ObservedObject var tab: BrowserTab
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 6) {
            if tab.isLoading {
                ProgressView().controlSize(.mini)
            }
            Text(tab.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .font(.system(size: 12))
            Button {
                browser.close(tab.id)
            } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.borderless)
            .help("Close Tab (⌘W)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(minWidth: 90, maxWidth: 200)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04))
        )
        .contentShape(Rectangle())
        .onTapGesture { browser.selectedTabID = tab.id }
    }
}

struct BrowserToolbar: View {
    @EnvironmentObject private var browser: BrowserModel
    @ObservedObject var tab: BrowserTab
    @FocusState private var addressFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button { tab.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!tab.canGoBack)
                .help("Back")
            Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!tab.canGoForward)
                .help("Forward")
            Button {
                if tab.isLoading { tab.webView.stopLoading() } else { tab.webView.reload() }
            } label: {
                Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
            }
            .help(tab.isLoading ? "Stop" : "Reload")

            HStack(spacing: 6) {
                RoutePill(resolution: browser.routeResolution(for: tab), mode: browser.proxy.settings.mode)
                TextField("Search DuckDuckGo or enter address", text: $tab.addressText)
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onSubmit {
                        tab.load(tab.addressText)
                        addressFocused = false
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

            Menu {
                Picker("Proxy Mode", selection: Binding(
                    get: { browser.proxy.settings.mode },
                    set: { browser.proxy.setMode($0) }
                )) {
                    ForEach(ProxyMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Proxy Settings…") { browser.showingProxySettings = true }
            } label: {
                Image(systemName: "network")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Proxy mode")

            Button { browser.burnSession() } label: { Image(systemName: "flame") }
                .help("Burn Session: wipe all cookies, cache and tabs (⇧⌘⌫)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .onChange(of: browser.focusAddressBarRequest) { _, _ in
            addressFocused = true
        }
        .onAppear {
            if tab.url == nil { addressFocused = true }
        }
    }
}

/// Subtle indicator of how the current tab's host is routed.
struct RoutePill: View {
    let resolution: RouteResolution
    let mode: ProxyMode

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .help(help)
    }

    private var label: String {
        switch resolution {
        case .direct: return "Direct"
        case .upstream: return "Proxied"
        case .blocked: return "Blocked"
        }
    }

    private var color: Color {
        switch resolution {
        case .direct: return .secondary
        case .upstream: return .green
        case .blocked: return .orange
        }
    }

    private var help: String {
        switch resolution {
        case .direct: return "Direct connection — mode: \(mode.displayName)"
        case .upstream(let proxy): return "Routed via \(proxy.summary) — mode: \(mode.displayName)"
        case .blocked(let reason): return reason
        }
    }
}

struct ProgressLine: View {
    @ObservedObject var tab: BrowserTab

    var body: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: geo.size.width * (tab.isLoading ? max(tab.progress, 0.05) : 0))
                .animation(.easeOut(duration: 0.2), value: tab.progress)
        }
        .frame(height: 2)
    }
}

struct Banner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.15))
    }
}
