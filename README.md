# NotAProxy — LightBrowser

A lightweight, native macOS browser (Swift, SwiftUI, WebKit) with a built-in tunnelling proxy
and FoxyProxy-style auto-routing rules.

- **No admin rights, no system changes.** No `sudo`, `networksetup`, privileged helpers or
  Network Extensions. The proxy setting lives only on the browser's own
  `WKWebsiteDataStore.proxyConfigurations`, so other apps are never affected.
- **Minimal browser.** Tabs, address/search bar, back / forward / reload. No bookmarks,
  history sync or password manager.
- **DuckDuckGo search.** Plain text typed into the address bar goes to
  `https://duckduckgo.com/?q=…`; anything that looks like a URL or host name loads directly.
- **Private by default.** Every session uses a non-persistent (in-memory) data store, so cookies,
  cache and storage disappear when the app quits. The 🔥 **Burn Session** button (⇧⌘⌫) wipes
  everything right away and starts over with a fresh tab.
- **Embedded tunnelling engine.** A local HTTP proxy on `127.0.0.1` (Network.framework
  `NWListener` / `NWConnection`) that sends each connection either directly or through an
  upstream **SOCKS5** or **HTTP CONNECT** proxy, with optional username / password auth.
- **Routing modes:** Direct (no proxy), Force Proxy (all traffic) and Auto-Route (match patterns).
  A small pill in the address bar shows whether the current tab is **Direct**, **Proxied** or
  **Blocked**.

Requires **macOS 14 Sonoma or newer** (for `WKWebsiteDataStore.proxyConfigurations`).

## Build and run

You need the Xcode command line tools (Swift 5.9 or newer). The Xcode app is not required.

```bash
swift build
```

```bash
swift run LightBrowser
```

Run the tests:

```bash
swift test
```

### Make an app bundle and a DMG

```bash
scripts/package_app.sh
```

This runs `swift build -c release`, wraps the binary in `dist/LightBrowser.app` with an
`Info.plist`, signs it ad hoc (no developer account needed) and creates
`dist/LightBrowser-<version>.dmg` with `hdiutil`. Nothing needs admin rights.

Options (environment variables):

| Variable      | Effect                                                         |
|---------------|----------------------------------------------------------------|
| `UNIVERSAL=1` | Build a universal binary (arm64 + x86_64).                     |
| `VERSION=1.2` | Set the version. Defaults to a `vX.Y.Z` tag on `HEAD`, else `0.1.0`. |
| `BUNDLE_ID=…` | Override the bundle identifier.                                |

Open the DMG and drag **LightBrowser** to Applications. The app is signed ad hoc, not notarized,
so the first time you open it, right-click it and choose **Open** (or remove the quarantine flag
with `xattr -dr com.apple.quarantine /Applications/LightBrowser.app`).

### CI

`.github/workflows/build.yml` runs on every push, pull request and `v*` tag on a macOS runner:
it builds, runs `swift test`, packages a universal DMG and uploads it as a workflow artifact.
Pushing a tag such as `v1.0.0` also attaches the DMG to a GitHub release.

## Proxy configuration

Settings are stored in `~/.config/lightbrowser/proxy-rules.json`. It is created on first launch
and written with `0600` permissions because it can hold a proxy password. Edit it either:

- in the app: the **network** menu in the toolbar → **Proxy Settings…** (⇧⌘P), or
- in a text editor, then click **Reload from Disk** in the settings sheet.

The default file routes `.onion` and `.internal` hosts through a local Tor SOCKS port:

```json
{
  "mode" : "autoRoute",
  "rules" : [
    { "action" : "proxy", "enabled" : true, "kind" : "wildcard", "pattern" : "*.onion" },
    { "action" : "proxy", "enabled" : true, "kind" : "wildcard", "pattern" : "*.internal" }
  ],
  "upstream" : {
    "host" : "127.0.0.1",
    "password" : "",
    "port" : 9050,
    "type" : "socks5",
    "username" : ""
  }
}
```

### Fields

- `mode`: `direct`, `forceProxy` or `autoRoute` (aliases `force`, `auto`, `none` are accepted).
- `upstream`: the tunnel to use, or leave it out for none.
  - `type`: `socks5` or `httpConnect` (aliases `socks`, `http`).
  - `host`, `port`: where the upstream proxy listens, e.g. Tor (`9050`), `ssh -D 1080`, or a
    corporate proxy (`3128`).
  - `username`, `password`: optional. SOCKS5 uses RFC 1929 auth; HTTP CONNECT uses
    `Proxy-Authorization: Basic`.
- `rules`: checked in order and the **first match wins**. Hosts that match no rule go direct.
  - `pattern`: matched against the host name, case-insensitively.
  - `kind`: `wildcard` (default) or `regex`. Writing a pattern as `/…/` also makes it a regex.
  - `action`: `proxy` (default) or `direct`. Use `direct` rules before broader `proxy` rules to
    make exceptions.
  - `enabled`: defaults to `true`.

### Pattern examples

| Pattern                       | Matches                                                 |
|-------------------------------|---------------------------------------------------------|
| `*.onion`                     | every onion service                                     |
| `*.example.com`               | `example.com` and every subdomain of it                 |
| `*example.com*`               | any host containing `example.com`, e.g. `myexample.com.cdn.net` |
| `host?.internal`              | `host1.internal`, `hostA.internal`, not `host12.internal` |
| `/^(.+\.)?corp\.lan$/`        | regex: `corp.lan` and its subdomains                   |

`*` matches any run of characters (dots included) and `?` matches exactly one. A scheme or path in
a wildcard pattern (`https://*.corp.example/path`) is ignored, so only the host is compared.

### Modes and the address-bar pill

| Mode        | Browser traffic                                                           |
|-------------|---------------------------------------------------------------------------|
| Direct      | WebKit connects directly; the local engine is not used.                   |
| Force Proxy | Every connection goes through the upstream proxy.                         |
| Auto-Route  | Hosts matching a `proxy` rule go through the upstream; the rest go direct. |

The pill shows **Direct**, **Proxied** or **Blocked**. Hover it to see which upstream is used.
**Blocked** means a host should be proxied but no usable upstream is configured: the engine then
refuses the connection (HTTP 403) rather than leaking it out directly. While the engine is
starting, WebKit is pointed at a closed port for the same reason.

### How it works

```
WKWebView ──(ProxyConfiguration: HTTP CONNECT → 127.0.0.1:<random port>)──▶ LocalProxyServer
                                                                              │ rules per host
                                              ┌───────────────────────────────┴──────────┐
                                              ▼                                          ▼
                                      direct NWConnection                upstream SOCKS5 / HTTP CONNECT
                                                                         handshake, then raw tunnel
```

- In Force Proxy and Auto-Route mode the browser's data store gets one `ProxyConfiguration`
  pointing at the local engine, which listens on a random loopback port and accepts only local
  connections.
- The engine handles `CONNECT host:port` (HTTPS and WebSockets) and absolute-form plain
  `http://` requests, which it rewrites to origin form with `Connection: close`.
- SOCKS5 requests send the host name rather than a locally resolved address, so DNS resolution
  happens at the proxy. That is required for `.onion` and avoids local DNS leaks.

## Keyboard shortcuts

| Shortcut | Action              |
|----------|---------------------|
| ⌘T / ⌘W  | New / close tab     |
| ⌘L       | Focus address bar   |
| ⌘R       | Reload              |
| ⌘[ / ⌘]  | Back / forward      |
| ⇧⌘] / ⇧⌘[ | Next / previous tab |
| ⇧⌘P      | Proxy settings      |
| ⇧⌘⌫      | Burn session        |

## Project layout

```
Package.swift
Sources/LightBrowserCore/   URL parser, rule matcher, settings store, SOCKS5 / HTTP codecs,
                            Network.framework tunnelling engine (LocalProxyServer)
Sources/LightBrowser/       SwiftUI + WebKit app (tabs, toolbar, route pill, settings sheet)
Tests/LightBrowserCoreTests unit tests, plus end-to-end tunnel tests against fake
                            SOCKS5 / HTTP CONNECT servers on 127.0.0.1
scripts/package_app.sh      release build → .app → .dmg
.github/workflows/build.yml CI
```
