# spark-widgets

Lightweight, native macOS frosted-glass desktop widgets for monitoring **NVIDIA DGX Spark** (or any Linux GPU + vLLM / llama.cpp) inference clusters in real time — **~0.1% CPU**, zero third-party dependencies, and zero SSH polling overhead.

<p align="center">
  <img src="assets/spark-widget-preview.png" alt="DGX Spark macOS Liquid Glass Desktop Widgets" width="700" />
</p>

## What Each Card Shows

- **Live `tok/s` + 60s rolling sparkline** (computed from Prometheus `vllm:generation_tokens_total` deltas)
- **Active model badge** (auto-detects running vLLM / llama.cpp server across configurable ports, plus TP=2 worker detection)
- **GPU Temperature (°C)** color-coded (`<68°C` green, `68–79°C` amber, `≥80°C` red), **Power (W)**, **GPU Utilization (%)**, and **Running/Waiting Requests**
- **Unified RAM & KV Cache progress bars** + **Swap usage**
- **MTP / Speculative Decoding accept length (`×`)**, **Prefix Cache hit rate (`%`)**, **Total Generated Tokens**, and **Uptime**
- **Graceful `OFFLINE` state** when a node is powered down

### macOS Native Behavior
- Sits cleanly on the **desktop layer** across all Spaces (above desktop wallpaper/icons, behind normal app windows)
- **Click & drag** anywhere on a card to place it wherever you want — positions persist automatically
- **Menu bar icon (`⚡`)**: Float Above Windows, Reset Widget Positions, Edit Config, Reload Config, Open Web UI, Quit
- Supports **1, 2, or N nodes** via `~/.config/spark-widgets/config.json`

---

## Quick Start

### 1. Deploy the zero-dependency telemetry agent on your Spark(s)

`agent/spark-statsd.py` uses only the Python standard library and exposes `GET /stats` on port `8087` (`nvidia-smi` + `/proc/meminfo` + local vLLM `/metrics`):

```bash
./agent/install-remote.sh spark@spark-1.local spark@spark-2.local
```

Verify from your Mac:
```bash
curl -s http://spark-1.local:8087/stats
```

*(Override ports via `SPARK_STATSD_PORT=8087` and `SPARK_MODEL_PORTS=8888,8001,8002`.)*

### 2. Configure your nodes on macOS

```bash
mkdir -p ~/.config/spark-widgets
cp config.example.json ~/.config/spark-widgets/config.json
```

Edit `~/.config/spark-widgets/config.json`:

```json
{
  "refresh_seconds": 2.5,
  "web_ui_url": "http://spark-1.local:8080/",
  "api_key": "optional-bearer-token-for-remote-https",
  "nodes": [
    {
      "id": "spark1",
      "title": "SPARK-1",
      "subtitle": "spark-1.local",
      "url": "http://spark-1.local:8087/stats",
      "fallback_url": "https://your-gateway.example.com/stats/spark1",
      "accent": "#3DD6FA"
    },
    {
      "id": "spark2",
      "title": "SPARK-2",
      "subtitle": "spark-2.local",
      "url": "http://spark-2.local:8087/stats",
      "fallback_url": "https://your-gateway.example.com/stats/spark2",
      "accent": "#AD7AFF"
    }
  ]
}
```

#### Automatic LAN ↔ Remote Failover
- If `fallback_url` is set, the widget uses your fast local LAN `url` at home and automatically fails over to `fallback_url` (with `Authorization: Bearer <api_key>`) when you're away on coffee-shop Wi-Fi — displaying a subtle `· WAN` badge and re-probing LAN every 30s to snap back automatically when you return home.
- Or point `url` directly at Tailscale / WireGuard IPs for zero-config remote access.

### 3. Compile & launch the native macOS app

Requires Xcode Command Line Tools (`swiftc`):

```bash
./macos/build.sh --launch
```

This builds `~/Applications/SparkWidgets.app`, installs a login `LaunchAgent` (`~/Library/LaunchAgents/com.sparkngx.widgets.plist`), and launches your desktop widgets immediately.

---

## Uninstall

```bash
launchctl bootout "gui/$(id -u)" ~/Library/LaunchAgents/com.sparkngx.widgets.plist 2>/dev/null || true
rm -rf ~/Applications/SparkWidgets.app ~/Library/LaunchAgents/com.sparkngx.widgets.plist
```

## License

MIT
