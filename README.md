<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>The Native Safari Multi-Environment Browser for macOS</strong></p>
  <p>Run dozens of isolated accounts side-by-side — powered by Apple's real Safari engine, Safari Private Browsing protection, 34 authentic Mac hardware presets, and built-in global proxy routing.</p>
  <p>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-en.png" width="100%" alt="Safarier Multi-Environment Manager and Browser" />
</div>

---

## Why Safarier?

Most multi-account or "fingerprint" browsers on the market are built on modified versions of Chrome that try to fake hardware parameters using injected scripts. Modern websites can easily detect those fake scripts.

**Safarier takes a fundamentally different approach:**

- **100% Real macOS Safari Engine**: Every Safarier window runs on Apple's native system `WebKit` engine. To any website, your connection signature, rendering engine, and system behavior are genuinely macOS Safari.
- **Safari Private Browsing Grade Protection**: Uses Apple's native anti-fingerprinting shield to protect Canvas, WebGL, and Audio signatures naturally — zero fake scripts, zero browser extensions required.
- **Complete Account Isolation**: Each environment runs in its own separate process and storage space. Cookies, login sessions, local storage, cache, and proxy routes never cross over between environments.

<div align="center">
  <img src="docs/assets/check-en.png" width="460" alt="Safarier Fingerprint Detection Result (Low Risk)" />
</div>

---

## Run from source

On macOS 14 or later with Xcode installed, run the following from the project directory:

```sh
scripts/dev.sh
```

To build `起源浏览器.app`, see the [packaging instructions](CONTRIBUTING.md#package-the-app).

---

## What Environments Can Safarier Simulate?

| Capability | What It Does for You |
|---|---|
| **Independent Account Spaces** | Create unlimited **Persistent** spaces (stay logged in forever) or **Temporary Private** spaces (auto-wiped when closed). Press **`⌘D`** to clone any environment in one click. |
| **Startup Tab Lists** | Configure multiple URLs per environment, reorder them, and pause individual tabs without deleting them. Enabled tabs open in order in one window with the first tab selected as Home. See [Startup Tabs](docs/startup-tabs.md). |
| **34 Real Mac Models** | Simulate **MacBook Pro 16" & 14"** (Apple Silicon XDR), **MacBook Air 15" & 13"**, **iMac 24" 4.5K**, **Mac Studio (5K Studio Display)**, **Mac mini (4K Retina)**, and **Mac Pro (6K XDR)** — complete with matching Retina ratio, P3 wide color, and HDR display traits. |
| **Auto Follow-Proxy Region** | Safarier detects the proxy exit region and time zone at launch. Automatic languages follow the effective time zone (for example, en-US for US time zones), including manually configured time zones. Custom languages take priority. |
| **Real Mac Font Isolation** | Enabled by default: blocks third-party fonts and filters built-in and downloaded CJK-specific fonts by the effective language. English profiles hide Songti, Hiragino Sans GB, PingFang and their localized aliases, while keeping common fonts and general character fallback. Restart the profile after language, time zone or font changes. |
| **Built-in All-Protocol Proxy** | No external proxy client needed. Paste a subscription URL or paste node links (`VLESS` / `Reality`, `VMess`, `Trojan`, `Shadowsocks` / `SS2022`, `AnyTLS`, `SOCKS5`, `HTTP`) directly. |
| **Two-Hop Proxy Chains** | Add a saved proxy, subscription node, or custom sing-box outbound as the upstream for a SOCKS5 / HTTP exit proxy. Environments and connection tests use the entire chain, with no fallback to a single hop or direct access. |
| **Zero-Leak Protection** | Every environment routes traffic and DNS strictly through its assigned node. If a proxy disconnects, page loading stops immediately and **never** falls back to your real local IP. |
| **Local Network Bypass (Skip System Proxy & TUN)** | Under Direct outbound, enable **Force Local Network** to automatically bind the active physical interface and local DNS so the window bypasses macOS system proxies and Clash/VPN TUN interfaces without affecting other apps or profiles. Fails closed if no physical interface is available. CLI supports `--bypass-system-proxy` / `--no-bypass-system-proxy`. |

[Clash YAML subscriptions and local files](docs/clash-upstream-proxies.md) support **HTTP / HTTPS, SOCKS5, Shadowsocks / SS2022, VMess, Trojan, AnyTLS, VLESS / Reality, Mieru, and Hysteria2** (including port hopping). All can be bound to environments or selected as upstreams. Only nodes are imported; Clash DNS, rules, and listeners are not applied.

Adding or refreshing a subscription uses the system network settings and automatically retries once without the system proxy after an HTTP 403 response. This retry applies only to subscription downloads.

If a remote subscription contains Hysteria2 links that would be skipped, Safarier automatically requests Clash format from the same URL. It uses the more complete response when it also preserves the existing usable nodes and their names.

Subscription tables and node pickers offer individual and batch **HTTPS latency** tests, with concurrent requests, an eight-second per-node deadline, and cancellation support. Both default to ascending latency; click the **HTTPS Latency** heading to reverse the order. Failed nodes always stay at the bottom, and unfinished tests follow successful nodes. In a picker, **Test Listed Nodes** tests every search match, or the entire subscription when the search is empty. The upstream editor measures the selected upstream; **Test Connection** on the saved exit measures the complete chain and reports the final exit IP.

---

## Configuring a Proxy Chain

Add or edit the final exit under **Proxies**, then select an upstream: **Saved Proxy**, **Subscription Node**, or **Custom**. You can add a new upstream proxy from the editor. Custom JSON accepts one sing-box outbound object; full configurations and user-specified `detour` fields are rejected.

Traffic follows **this Mac → upstream → exit proxy → website**. Select the saved exit proxy in an environment to use the chain. All environments using that proxy share its upstream settings; restart them after changes. Connection tests and automatic language/time zone detection use the final exit. This version covers TCP browsing and supports exactly two hops: a proxy cannot reference itself or use another chained proxy as its upstream. Referenced proxies and subscriptions cannot be deleted; a missing upstream node prevents connection.

CLI equivalents (replace the IDs with actual values):

```sh
safarier proxy update EXIT_PROXY_ID --upstream-proxy ENTRY_PROXY_ID
safarier proxy update EXIT_PROXY_ID --upstream-sub SUBSCRIPTION_ID --upstream-node "Node name"
safarier proxy update EXIT_PROXY_ID --upstream-json-file /path/to/outbound.json
safarier proxy update EXIT_PROXY_ID --upstream-proxy none
```

Account passwords are stored as plain text in profile data; 2FA keys and proxy passwords are stored as plain text in the separate local `credentials.json` file (`0600` permissions). Viewing locally stored values does not trigger a Keychain authorization prompt. Legacy Keychain values migrate automatically when macOS permits a non-interactive read; blocked legacy values cannot be silently recovered and must be re-entered. Leaving the proxy password field blank does not overwrite the saved password.

Custom JSON may contain credentials and is stored in the proxy metadata file with `0600` permissions; remove credentials before sharing it.

Saving any upstream uses proxy document version 2. Older Safarier versions reject that file instead of silently using a single hop. Before downgrading, remove all upstreams and save them in the newer version. Chains saved by earlier development builds must be saved again to gain this protection.

---

## Authentic Safari Browsing Experience

<div align="center">
  <img src="docs/assets/browser-en.png" width="100%" alt="Safarier Native Safari Browsing Experience" />
</div>

Safarier is designed to feel right at home for every Mac and Safari user:

- **Unified Safari Toolbar & Smart Address Bar**: Displays the current environment badge, security lock, loading progress, and supports right-click **Paste and Go / Paste and Search**.
- **Accounts and Passwords**: On a matching HTTPS sign-in page, the browser automatically fills recognized empty login fields from this profile. If several accounts match, a chooser appears instead. Use the exact sign-in host (a domain without `www.` also matches its `www.` site). On a recognized 2FA page, the browser shows the current code for you to copy. It accepts Base32 keys and six-digit, 30-second SHA1 TOTP setup links. The key next to the address bar also lets you view codes and save or update a password in the local credential file. If automatic filling is unavailable, focus a login field and press `⇧⌘L`. The browser does not capture passwords typed on the web page or submit the form.
- **Extension Management** (macOS 15.4+ to run extensions): In the manager sidebar, choose **Extension Management** and drop or select a ZIP, a folder containing `manifest.json`, or an `.appex` bundle. A ZIP may include a parent folder and must contain just one extension. Packages stay on this Mac and start disabled. Enabling an extension applies to all existing and future profiles. It can run scripts on permitted sites, but its data stays separate per profile. Previously enabled per-profile extensions require confirmation before global use. Choose **Update** to review a newer package and its permissions. A successful update unloads and deletes the old package without keeping a backup. Restart running profiles to load the new version. Enabled extension icons appear on all pages. Click an icon to open its pop-up or the puzzle piece to see the full list and load status.
- **Complete Safari Right-Click Menu**: Open links, images, videos, or frames in a new tab, background tab, or new window; save pages; inspect elements; or highlight text and **Search with Google directly inside the current environment's proxy** (never jumping out to your system default browser).
- **Seamless Multi-Window & Multi-Tab Workflow**: Native macOS tabs, tab overview grid, and instant **`⌘\`` / `⌘·`** switching across multiple windows and environments.

### Essential Shortcuts

| Action | Shortcut | Action | Shortcut |
|---|---|---|---|
| **New Tab / New Window** | `⌘T` / `⌘N` | **Switch Windows (EN & CN IME)** | `⌘\`` / `⌘·` |
| **Reopen Last Closed Tab** | `⇧⌘T` | **Switch to Tab 1–8 / Last Tab** | `⌘1`–`⌘8` / `⌘9` |
| **Close Tab / Close Other Tabs** | `⌘W` / `⌥⌘W` | **Next / Previous Tab** | `⇧⌘]` / `⇧⌘[` |
| **Focus Address Bar** | `⌘L` | **Show All Tabs Overview** | `⇧⌘\` |
| **Reload / Force Reload** | `⌘R` / `⌥⌘R` | **Zoom Page / Zoom Text Only** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **Find on Page / Use Selection** | `⌘F` / `⌘E` | **Web Inspector / Page Source** | `⌥⌘I` / `⌥⌘U` |
| **Save Page / Export PDF** | `⌘S` / `⌘P` | **Show Downloads / Open Manager** | `⌥⌘L` / `⌥⌘0` |

---

## Contributing

For the project layout, runtime capability checks, proxy behavior and verification with `swift test` and `safarier probe`, see the [Contributing Guide](CONTRIBUTING.md).

---

## License & Acknowledgments

Safarier is built natively with Swift and Apple WebKit for macOS. `起源浏览器.app` bundles an unmodified Universal helper build of [SagerNet/sing-box](https://sing-box.sagernet.org/) (GPL-3.0-or-later) for multi-protocol proxy routing; full license notices are included inside the application bundle under `Contents/Resources/ThirdParty/sing-box/`.

- Community & Links: [LINUX DO](https://linux.do)


Mieru uses an unmodified official helper for Apple Silicon and Intel Macs. Its GPL license and source location ship under `Contents/Resources/ThirdParty/mieru/`. Run `scripts/build-mieru.sh` before packaging to prepare and verify the helper.
