import LightBrowserCore
import SwiftUI

/// Sheet for editing the mode, the upstream tunnel and the auto-route rules.
/// Edits a draft; "Save" writes `~/.config/lightbrowser/proxy-rules.json` and applies it live.
struct ProxySettingsView: View {
    @ObservedObject var controller: ProxyController
    @Environment(\.dismiss) private var dismiss

    @State private var draft = ProxySettings()
    @State private var upstreamEnabled = true
    @State private var upstreamType: UpstreamProtocol = .socks5
    @State private var host = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var testHost = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Proxy Settings").font(.title2.bold())

            GroupBox("Mode") {
                Picker("Mode", selection: $draft.mode) {
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Upstream tunnel") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Use an upstream proxy", isOn: $upstreamEnabled)
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("Protocol")
                            Picker("Protocol", selection: $upstreamType) {
                                ForEach(UpstreamProtocol.allCases, id: \.self) { Text($0.displayName).tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 220)
                        }
                        GridRow {
                            Text("Host")
                            HStack {
                                TextField("127.0.0.1", text: $host).frame(minWidth: 180)
                                Text("Port")
                                TextField("9050", text: $port).frame(width: 70)
                            }
                        }
                        GridRow {
                            Text("Username")
                            TextField("optional", text: $username)
                        }
                        GridRow {
                            Text("Password")
                            SecureField("optional", text: $password)
                        }
                    }
                    .disabled(!upstreamEnabled)
                    .textFieldStyle(.roundedBorder)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Auto-route rules (first match wins; unmatched hosts go direct)") {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach($draft.rules) { $rule in
                                RuleRow(rule: $rule) {
                                    draft.rules.removeAll { $0.id == rule.id }
                                }
                            }
                        }
                    }
                    .frame(minHeight: 120, maxHeight: 220)
                    HStack {
                        Button {
                            draft.rules.append(ProxyRule(pattern: "*.example.com"))
                        } label: {
                            Label("Add Rule", systemImage: "plus")
                        }
                        Spacer()
                        TextField("Test a host, e.g. foo.onion", text: $testHost)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                        Text(testResult).font(.callout).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                    }
                    Text("Wildcards: * matches anything (dots included), ? one character. *.example.com also matches example.com. Use the Regex kind for regular expressions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Text(engineStatus).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }

            HStack {
                Button("Open JSON File") { controller.openConfigFile() }
                Button("Reveal in Finder") { controller.revealConfigFile() }
                Button("Reload from Disk") {
                    controller.reloadFromDisk()
                    loadDraft()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    controller.apply(currentSettings)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear(perform: loadDraft)
    }

    private var engineStatus: String {
        var parts: [String] = []
        if let port = controller.localPort {
            parts.append("Local tunnel engine listening on 127.0.0.1:\(port)")
        } else {
            parts.append(controller.engineError ?? "Local tunnel engine starting…")
        }
        parts.append("Config: \(controller.store.fileURL.path)")
        return parts.joined(separator: " · ")
    }

    private var portValue: UInt16? {
        guard let value = UInt16(port.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return value
    }

    private var isValid: Bool {
        if draft.rules.contains(where: { $0.validationError != nil }) { return false }
        if upstreamEnabled {
            return !host.trimmingCharacters(in: .whitespaces).isEmpty && portValue != nil
        }
        return true
    }

    private var currentSettings: ProxySettings {
        var s = draft
        s.upstream = upstreamEnabled
            ? UpstreamProxy(type: upstreamType,
                            host: host.trimmingCharacters(in: .whitespaces),
                            port: portValue ?? 0,
                            username: username,
                            password: password)
            : nil
        return s
    }

    private var testResult: String {
        let h = testHost.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return "" }
        switch currentSettings.resolve(host: h) {
        case .direct: return "→ Direct"
        case .upstream: return "→ Proxied"
        case .blocked: return "→ Blocked"
        }
    }

    private func loadDraft() {
        draft = controller.settings
        if let upstream = controller.settings.upstream {
            upstreamEnabled = true
            upstreamType = upstream.type
            host = upstream.host
            port = upstream.port > 0 ? String(upstream.port) : ""
            username = upstream.username
            password = upstream.password
        } else {
            upstreamEnabled = false
        }
    }
}

struct RuleRow: View {
    @Binding var rule: ProxyRule
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: $rule.enabled).labelsHidden()
            TextField("*.onion", text: $rule.pattern)
                .textFieldStyle(.roundedBorder)
                .foregroundStyle(rule.validationError == nil ? Color.primary : Color.red)
                .help(rule.validationError ?? "Pattern matched against the host name")
            Picker("Kind", selection: $rule.kind) {
                Text("Wildcard").tag(PatternKind.wildcard)
                Text("Regex").tag(PatternKind.regex)
            }
            .labelsHidden()
            .frame(width: 100)
            Picker("Action", selection: $rule.action) {
                Text("Proxy").tag(RuleAction.proxy)
                Text("Direct").tag(RuleAction.direct)
            }
            .labelsHidden()
            .frame(width: 90)
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
    }
}
