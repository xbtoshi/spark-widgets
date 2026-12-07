import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - User Configuration (~/.config/spark-widgets/config.json)

struct AppConfigFile: Codable {
    var refresh_seconds: Double?
    var web_ui_url: String?
    var api_key: String?
    var nodes: [NodeEntry]

    struct NodeEntry: Codable {
        var id: String
        var title: String
        var subtitle: String
        var arch_subtitle: String?
        var url: String
        var fallback_url: String?
        var api_key: String?
        var accent: String?
    }
}

struct SparkNodeConfig {
    let id: String
    let title: String
    let subtitle: String
    let archSubtitleOverride: String?
    let url: URL
    let fallbackURL: URL?
    let apiKey: String?
    let accent: Color
}

enum ConfigStore {
    static var configDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/spark-widgets", isDirectory: true)
    }

    static var configURL: URL {
        configDir.appendingPathComponent("config.json")
    }

    static let defaultConfig = AppConfigFile(
        refresh_seconds: 2.5,
        web_ui_url: "http://spark-1.local:8080/",
        nodes: [
            .init(
                id: "spark1",
                title: "SPARK-1",
                subtitle: "spark-1.local",
                url: "http://spark-1.local:8087/stats",
                accent: "#3DD6FA"
            ),
            .init(
                id: "spark2",
                title: "SPARK-2",
                subtitle: "spark-2.local",
                url: "http://spark-2.local:8087/stats",
                accent: "#AD7AFF"
            ),
        ]
    )

    static func load() -> (refreshSeconds: Double, webUIURL: URL?, nodes: [SparkNodeConfig]) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configURL.path) {
            try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(defaultConfig) {
                try? data.write(to: configURL)
            }
        }

        let parsed: AppConfigFile
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode(AppConfigFile.self, from: data),
           !decoded.nodes.isEmpty {
            parsed = decoded
        } else {
            parsed = defaultConfig
        }

        let palette: [Color] = [
            Color(red: 0.24, green: 0.84, blue: 0.98),
            Color(red: 0.68, green: 0.48, blue: 1.0),
            Color(red: 0.30, green: 0.90, blue: 0.56),
            Color(red: 1.0, green: 0.68, blue: 0.28),
        ]

        let nodes: [SparkNodeConfig] = parsed.nodes.enumerated().compactMap { idx, entry in
            guard let u = URL(string: entry.url) else { return nil }
            let fb = entry.fallback_url.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let key = (entry.api_key?.isEmpty == false ? entry.api_key : parsed.api_key)
            let color = entry.accent.flatMap(colorFromHex) ?? palette[idx % palette.count]
            return SparkNodeConfig(
                id: entry.id,
                title: entry.title,
                subtitle: entry.subtitle,
                archSubtitleOverride: entry.arch_subtitle,
                url: u,
                fallbackURL: fb,
                apiKey: key,
                accent: color
            )
        }
        let refresh = max(1.0, min(60.0, parsed.refresh_seconds ?? 2.5))
        let webURL = parsed.web_ui_url.flatMap { URL(string: $0) }
        return (refresh, webURL, nodes)
    }
}

private func colorFromHex(_ hex: String) -> Color? {
    var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let val = UInt64(s, radix: 16) else { return nil }
    let r = Double((val >> 16) & 0xFF) / 255.0
    let g = Double((val >> 8) & 0xFF) / 255.0
    let b = Double(val & 0xFF) / 255.0
    return Color(red: r, green: g, blue: b)
}

// MARK: - Telemetry Models

struct SparkStats: Decodable {
    let hostname: String
    let ts: Int
    let gpu: GPUStats
    let memory: MemoryStats
    let system: SystemStats
    let inference: InferenceStats

    struct GPUStats: Decodable {
        let temp_c: Int?
        let power_w: Double?
        let gpu_util_pct: Int?
        let gpu_name: String?
    }

    struct MemoryStats: Decodable {
        let mem_total_gb: Double
        let mem_used_gb: Double
        let mem_avail_gb: Double
        let mem_pct: Double
        let swap_used_gb: Double
        let swap_total_gb: Double
    }

    struct SystemStats: Decodable {
        let uptime_s: Int
        let load_1m: Double
    }

    struct InferenceStats: Decodable {
        let serving: Bool
        let engine: String
        let quant: String?
        let port: Int?
        let model: String
        let max_ctx: Int?
        let gen_tps: Double
        let prompt_tps: Double
        let running_reqs: Int
        let waiting_reqs: Int
        let kv_cache_pct: Double
        let prefix_hit_pct: Double?
        let spec_accept_len: Double?
        let total_gen_tokens: Int
        let total_prompt_tokens: Int
    }
}

// MARK: - Shared Display Preferences

@MainActor
final class WidgetPreferences: ObservableObject {
    private static let showArchKey = "SparkWidgetsShowArchitecture"

    @Published var showArchitecture: Bool {
        didSet {
            UserDefaults.standard.set(showArchitecture, forKey: Self.showArchKey)
        }
    }

    init() {
        self.showArchitecture = UserDefaults.standard.bool(forKey: Self.showArchKey)
    }

    func toggleArchitecture() {
        showArchitecture.toggle()
    }
}

// MARK: - Poller ViewModel

@MainActor
final class SparkMonitor: ObservableObject {
    let config: SparkNodeConfig
    let refreshSeconds: Double
    @Published var stats: SparkStats?
    @Published var online: Bool = false
    @Published var usingFallback: Bool = false
    @Published var tpsHistory: [Double] = Array(repeating: 0, count: 28)

    private var timer: Timer?
    private let session: URLSession
    private var lastPrimaryProbe: Date = .distantPast
    private var inFlight: Bool = false

    init(config: SparkNodeConfig, refreshSeconds: Double) {
        self.config = config
        self.refreshSeconds = refreshSeconds
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.5
        cfg.timeoutIntervalForResource = 4.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        self.session = URLSession(configuration: cfg)
    }

    func start() {
        fetch()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: refreshSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.fetch()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func makeRequest(url: URL, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        if let key = config.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    func fetch() {
        guard !inFlight else { return }
        inFlight = true

        // While on remote fallback (e.g. away from home LAN), re-probe primary LAN every 30s to snap back automatically
        let shouldTryPrimary = !usingFallback || Date().timeIntervalSince(lastPrimaryProbe) >= 30.0
        if shouldTryPrimary {
            lastPrimaryProbe = Date()
            let req = makeRequest(url: config.url, timeout: config.fallbackURL != nil ? 1.2 : 2.5)
            session.dataTask(with: req) { [weak self] data, resp, err in
                guard let self else { return }
                if let data, err == nil,
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let decoded = try? JSONDecoder().decode(SparkStats.self, from: data) {
                    Task { @MainActor in
                        self.recordSuccess(decoded, fallback: false)
                    }
                    return
                }
                if let fb = self.config.fallbackURL {
                    self.fetchFallback(fb)
                } else {
                    Task { @MainActor in self.recordFailure() }
                }
            }.resume()
        } else if let fb = config.fallbackURL {
            fetchFallback(fb)
        } else {
            inFlight = false
        }
    }

    nonisolated private func fetchFallback(_ url: URL) {
        let req = makeRequestSync(url: url, apiKey: config.apiKey, timeout: 3.5)
        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if let data, err == nil,
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let decoded = try? JSONDecoder().decode(SparkStats.self, from: data) {
                Task { @MainActor in
                    self.recordSuccess(decoded, fallback: true)
                }
            } else {
                Task { @MainActor in
                    self.recordFailure()
                }
            }
        }.resume()
    }

    nonisolated private func makeRequestSync(url: URL, apiKey: String?, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        if let key = apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func recordSuccess(_ decoded: SparkStats, fallback: Bool) {
        self.inFlight = false
        self.stats = decoded
        self.online = true
        self.usingFallback = fallback
        self.tpsHistory.append(decoded.inference.gen_tps)
        if self.tpsHistory.count > 28 {
            self.tpsHistory.removeFirst(self.tpsHistory.count - 28)
        }
    }

    private func recordFailure() {
        self.inFlight = false
        self.online = false
        self.tpsHistory.append(0)
        if self.tpsHistory.count > 28 {
            self.tpsHistory.removeFirst(self.tpsHistory.count - 28)
        }
    }
}

// MARK: - Formatting Helpers

private func shortModelName(_ raw: String) -> String {
    let m = raw.lowercased()
    if m.contains("looped") { return "Qwen4 Looped v3" }
    if m.contains("cyber-frost") { return "Cyber-Frost NVFP4" }
    if m.contains("dealignai") { return "Qwen4 Uncensored" }
    if m.contains("deepseek") { return "DS 4.1 Flash" }
    if m.contains("qwen4") { return "Qwen 4 35B" }
    if m.contains("inkling") { return "Inkling 2 Mini" }
    if raw.count > 20 { return String(raw.prefix(19)) + "…" }
    return raw
}

private func formatCompactContext(_ maxCtx: Int?) -> String? {
    guard let maxCtx, maxCtx > 0 else { return nil }
    if maxCtx >= 1_048_576 && maxCtx % 1_048_576 == 0 {
        return "\(maxCtx / 1_048_576)M"
    }
    if maxCtx >= 1_000_000 {
        let m = Double(maxCtx) / 1_000_000.0
        return m.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
    }
    if maxCtx >= 1024 && maxCtx % 1024 == 0 {
        return "\(maxCtx / 1024)K"
    }
    if maxCtx >= 1000 {
        return "\(maxCtx / 1000)K"
    }
    return "\(maxCtx)"
}

private func detectQuantLabel(explicit: String?, engine: String, model: String) -> String? {
    if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return explicit.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let m = model.lowercased()
    if m.contains("nvfp4") { return "NVFP4" }
    if m.contains("mxfp8") { return "MXFP8" }
    if m.contains("mxfp4") { return "MXFP4" }
    if m.contains("fp8") { return "FP8" }
    if m.contains("fp4") { return "FP4" }
    if m.contains("exl3") { return "EXL3" }
    if m.contains("bf16") { return "BF16" }
    if m.contains("awq") { return "AWQ" }
    if m.contains("gptq") { return "GPTQ" }
    if m.contains("gguf") { return "GGUF" }
    if engine.lowercased() == "tensorfold" { return "FP8" }
    return nil
}

private func architectureSubtitle(override: String?, stats: SparkStats?, online: Bool) -> String {
    if let override, !override.isEmpty { return override }
    guard online, let inf = stats?.inference else { return "Offline" }
    if !inf.serving || inf.engine.lowercased() == "idle" { return "Idle" }

    let engineRaw = inf.engine.lowercased()
    let engineLabel: String
    switch engineRaw {
    case "tensorfold": engineLabel = "TensorFold"
    case "hibana": engineLabel = "Hibana"
    case "vllm": engineLabel = "vLLM"
    case "sglang": engineLabel = "SGLang"
    case "llamacpp", "llama.cpp", "llama-server": engineLabel = "llama.cpp"
    case "tp2-worker": engineLabel = "EXL3 TP=2"
    case "server": engineLabel = "OpenAI API"
    default: engineLabel = inf.engine
    }

    let quant = detectQuantLabel(explicit: inf.quant, engine: engineRaw, model: inf.model)
    let head = quant.map { "\(engineLabel) \($0)" } ?? engineLabel
    if let ctx = formatCompactContext(inf.max_ctx) {
        return "\(head) · \(ctx)"
    }
    return head
}

private func formatCompactTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000.0) }
    if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000.0) }
    return "\(n)"
}

private func formatUptime(_ sec: Int) -> String {
    let d = sec / 86400
    let h = (sec % 86400) / 3600
    let m = (sec % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
}

private func tempColor(_ c: Int?) -> Color {
    guard let c else { return .secondary }
    if c >= 80 { return Color(red: 1.0, green: 0.32, blue: 0.32) }
    if c >= 68 { return Color(red: 1.0, green: 0.72, blue: 0.24) }
    return Color(red: 0.30, green: 0.90, blue: 0.56)
}

private func memBarColor(_ pct: Double) -> Color {
    if pct >= 90 { return Color(red: 1.0, green: 0.35, blue: 0.35) }
    if pct >= 80 { return Color(red: 1.0, green: 0.74, blue: 0.26) }
    return Color(red: 0.36, green: 0.76, blue: 1.0)
}

// MARK: - SwiftUI Widget Card

struct LegacyVisualEffectBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct SparklineView: View {
    let values: [Double]
    let accent: Color

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(values.max() ?? 1.0, 10.0)
            let w = geo.size.width
            let h = geo.size.height
            let step = values.count > 1 ? w / CGFloat(values.count - 1) : w

            ZStack {
                Path { path in
                    guard !values.isEmpty else { return }
                    for (idx, val) in values.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = h - (CGFloat(min(val / maxVal, 1.0)) * (h - 4) + 2)
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: h))
                            path.addLine(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [accent.opacity(0.32), accent.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Path { path in
                    guard !values.isEmpty else { return }
                    for (idx, val) in values.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = h - (CGFloat(min(val / maxVal, 1.0)) * (h - 4) + 2)
                        if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(accent.opacity(0.9), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

struct SparkCardView: View {
    @ObservedObject var monitor: SparkMonitor
    @ObservedObject var prefs: WidgetPreferences

    private var isActive: Bool {
        guard monitor.online, let inf = monitor.stats?.inference else { return false }
        return inf.running_reqs > 0 || inf.gen_tps > 0.5
    }

    private var statusColor: Color {
        if !monitor.online { return Color(red: 1.0, green: 0.32, blue: 0.32) }
        if isActive { return monitor.config.accent }
        if monitor.stats?.inference.serving == true { return Color(red: 0.28, green: 0.90, blue: 0.54) }
        return Color(red: 1.0, green: 0.76, blue: 0.26)
    }

    private var displaySubtitle: String {
        if prefs.showArchitecture {
            return architectureSubtitle(
                override: monitor.config.archSubtitleOverride,
                stats: monitor.stats,
                online: monitor.online
            )
        }
        return monitor.usingFallback ? "\(monitor.config.subtitle) · WAN" : monitor.config.subtitle
    }

    var body: some View {
        ZStack {
            if #available(macOS 26.0, *) {
                Color.clear
            } else {
                LegacyVisualEffectBlur()
                    .overlay(Color.black.opacity(0.38))
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: statusColor.opacity(0.85), radius: isActive ? 5 : 2)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(monitor.config.title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text(displaySubtitle)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(prefs.showArchitecture ? monitor.config.accent.opacity(0.92) : .white.opacity(0.74))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .animation(.easeInOut(duration: 0.16), value: prefs.showArchitecture)
                    }
                    .help("Click widget to toggle host / engine identity")

                    Spacer()

                    Text(monitor.online ? shortModelName(monitor.stats?.inference.model ?? "Idle") : "OFFLINE")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundColor(monitor.online ? .white.opacity(0.92) : Color(red: 1.0, green: 0.45, blue: 0.45))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(monitor.online ? monitor.config.accent.opacity(0.22) : Color.red.opacity(0.22))
                                .overlay(
                                    Capsule().stroke(
                                        monitor.online ? monitor.config.accent.opacity(0.45) : Color.red.opacity(0.45),
                                        lineWidth: 0.8
                                    )
                                )
                        )
                }

                if monitor.online, let s = monitor.stats {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(String(format: "%.1f", s.inference.gen_tps))
                                    .font(.system(size: 26, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(s.inference.gen_tps > 0.5 ? monitor.config.accent : .white.opacity(0.92))
                                    .shadow(color: .black.opacity(0.55), radius: 2, x: 0, y: 1)
                                Text("tok/s")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundColor(.white.opacity(0.78))
                            }
                            SparklineView(values: monitor.tpsHistory, accent: monitor.config.accent)
                                .frame(height: 22)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .trailing, spacing: 4) {
                            HStack(spacing: 10) {
                                MetricPill(
                                    label: "TEMP",
                                    value: s.gpu.temp_c.map { "\($0)°C" } ?? "—",
                                    valueColor: tempColor(s.gpu.temp_c)
                                )
                                MetricPill(
                                    label: "PWR",
                                    value: s.gpu.power_w.map { String(format: "%.0fW", $0) } ?? "—",
                                    valueColor: .white.opacity(0.9)
                                )
                            }
                            HStack(spacing: 10) {
                                MetricPill(
                                    label: "GPU",
                                    value: s.gpu.gpu_util_pct.map { "\($0)%" } ?? "—",
                                    valueColor: (s.gpu.gpu_util_pct ?? 0) > 10 ? monitor.config.accent : .white.opacity(0.85)
                                )
                                MetricPill(
                                    label: "REQS",
                                    value: s.inference.waiting_reqs > 0
                                        ? "\(s.inference.running_reqs)+\(s.inference.waiting_reqs)"
                                        : "\(s.inference.running_reqs)",
                                    valueColor: s.inference.running_reqs > 0 ? monitor.config.accent : .white.opacity(0.85)
                                )
                            }
                        }
                    }

                    VStack(spacing: 6) {
                        ProgressRow(
                            title: "RAM",
                            detail: String(format: "%.1f / %.0f GB (%.0f%%)", s.memory.mem_used_gb, s.memory.mem_total_gb, s.memory.mem_pct),
                            fraction: min(max(s.memory.mem_pct / 100.0, 0), 1),
                            tint: memBarColor(s.memory.mem_pct)
                        )
                        ProgressRow(
                            title: "KV",
                            detail: String(format: "%.1f%% used · Swap %.1fG", s.inference.kv_cache_pct, s.memory.swap_used_gb),
                            fraction: min(max(s.inference.kv_cache_pct / 100.0, 0), 1),
                            tint: monitor.config.accent
                        )
                    }

                    HStack(spacing: 0) {
                        FooterTag(text: s.inference.spec_accept_len.map { String(format: "MTP %.2f×", $0) } ?? "MTP off")
                        Spacer()
                        FooterTag(text: s.inference.prefix_hit_pct.map { String(format: "Cache %.0f%%", $0) } ?? "Cache —")
                        Spacer()
                        FooterTag(text: "Gen \(formatCompactTokens(s.inference.total_gen_tokens))")
                        Spacer()
                        FooterTag(text: "Up \(formatUptime(s.system.uptime_s))")
                    }
                    .padding(.top, 1)
                } else {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(spacing: 4) {
                            Text("Unreachable")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundColor(.white.opacity(0.75))
                            Text(prefs.showArchitecture ? "Engine offline" : (monitor.config.url.host ?? ""))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white.opacity(0.4))
                        }
                        Spacer()
                    }
                    Spacer()
                }
            }
            .padding(15)
        }
        .frame(width: 316, height: 214)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            Group {
                if #available(macOS 26.0, *) {
                    // Subtle accent rim only when actively generating; native Liquid Glass provides the specular rim at rest
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(isActive ? monitor.config.accent.opacity(0.55) : Color.clear, lineWidth: 1.2)
                } else {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(
                            isActive ? monitor.config.accent.opacity(0.55) : Color.white.opacity(0.18),
                            lineWidth: isActive ? 1.2 : 0.9
                        )
                }
            }
        )
    }
}

struct MetricPill: View {
    let label: String
    let value: String
    let valueColor: Color

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .rounded))
                .foregroundColor(.white.opacity(0.70))
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(valueColor)
                .shadow(color: .black.opacity(0.50), radius: 1.5, x: 0, y: 1)
        }
        .frame(width: 48, alignment: .trailing)
    }
}

struct ProgressRow: View {
    let title: String
    let detail: String
    let fraction: Double
    let tint: Color

    var body: some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.82))
                Spacer()
                Text(detail)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.88))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.black.opacity(0.28))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                        .animation(.easeInOut(duration: 0.35), value: fraction)
                }
            }
            .frame(height: 5)
        }
    }
}

struct FooterTag: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundColor(.white.opacity(0.78))
    }
}

// MARK: - Draggable Desktop Widget Window

final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class DesktopWidgetWindow: NSWindow {
    private let posKey: String
    private var glassBackingView: NSView?
    var onSingleClick: (() -> Void)?

    init(id: String, rootView: AnyView, defaultOrigin: NSPoint, onSingleClick: (() -> Void)? = nil) {
        self.posKey = "SparkWidgetPos_\(id)"
        self.onSingleClick = onSingleClick
        let rect = NSRect(origin: defaultOrigin, size: NSSize(width: 316, height: 214))
        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.appearance = NSAppearance(named: .darkAqua)
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.ignoresMouseEvents = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        self.applyPinMode(pinnedAbove: UserDefaults.standard.bool(forKey: "SparkWidgetsPinnedAbove"))

        let hosting = DraggableHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: rect.size)
        hosting.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: rect.size))
            glass.cornerRadius = 22
            glass.autoresizingMask = [.width, .height]
            glass.contentView = hosting
            self.glassBackingView = glass
            self.contentView = glass
            self.applyGlassStyle(clearGlass: UserDefaults.standard.bool(forKey: "SparkWidgetsClearGlass"))
        } else {
            self.contentView = hosting
        }

        if let saved = UserDefaults.standard.string(forKey: posKey) {
            self.setFrameOrigin(NSPointFromString(saved))
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(NSStringFromPoint(self.frame.origin), forKey: self.posKey)
        }
    }

    func applyGlassStyle(clearGlass: Bool) {
        if #available(macOS 26.0, *), let glass = self.glassBackingView as? NSGlassEffectView {
            glass.style = clearGlass ? .clear : .regular
            glass.tintColor = clearGlass
                ? NSColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 0.36)
                : NSColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 0.56)
        }
    }

    func applyPinMode(pinnedAbove: Bool) {
        if pinnedAbove {
            self.level = .floating
        } else {
            let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            self.level = NSWindow.Level(rawValue: desktopLevel)
        }
    }

    func resetPosition(to origin: NSPoint) {
        UserDefaults.standard.removeObject(forKey: posKey)
        self.setFrameOrigin(origin)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let startMouse = NSEvent.mouseLocation
            let startOrigin = self.frame.origin
            self.performDrag(with: event)
            let endMouse = NSEvent.mouseLocation
            let endOrigin = self.frame.origin
            let movedWin = hypot(endOrigin.x - startOrigin.x, endOrigin.y - startOrigin.y)
            let movedMouse = hypot(endMouse.x - startMouse.x, endMouse.y - startMouse.y)
            if movedWin < 1.5 && movedMouse < 4.0 {
                onSingleClick?()
            }
            return
        }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windows: [DesktopWidgetWindow] = []
    private var monitors: [SparkMonitor] = []
    private let prefs = WidgetPreferences()
    private var statusItem: NSStatusItem?
    private var pinMenuItem: NSMenuItem?
    private var clearGlassMenuItem: NSMenuItem?
    private var showArchMenuItem: NSMenuItem?
    private var webUIURL: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadAndMountWidgets()
        setupMenuBar()
    }

    private func loadAndMountWidgets() {
        for m in monitors { m.stop() }
        for w in windows { w.close() }
        monitors.removeAll()
        windows.removeAll()

        let (refresh, webURL, nodes) = ConfigStore.load()
        self.webUIURL = webURL
        let origins = defaultOrigins(count: nodes.count)

        for (idx, cfg) in nodes.enumerated() {
            let mon = SparkMonitor(config: cfg, refreshSeconds: refresh)
            monitors.append(mon)
            let view = AnyView(SparkCardView(monitor: mon, prefs: prefs))
            let win = DesktopWidgetWindow(
                id: cfg.id,
                rootView: view,
                defaultOrigin: origins[idx],
                onSingleClick: { [weak self] in
                    self?.toggleShowArchitecture()
                }
            )
            win.orderFrontRegardless()
            windows.append(win)
            mon.start()
        }
    }

    private func defaultOrigins(count: Int) -> [NSPoint] {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let h: CGFloat = 214
        let leftMargin: CGFloat = 24
        let topMargin: CGFloat = 24
        let gap: CGFloat = 14
        let x = frame.minX + leftMargin
        return (0..<count).map { i in
            let y = frame.maxY - h - topMargin - CGFloat(i) * (h + gap)
            return NSPoint(x: x, y: max(frame.minY + 20, y))
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            let img = NSImage(systemSymbolName: "bolt.horizontal.fill", accessibilityDescription: "Spark Widgets")
            img?.isTemplate = true
            btn.image = img
        }
        let menu = NSMenu()
        let titleItem = NSMenuItem(title: "Spark Widgets", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(NSMenuItem.separator())

        let pin = NSMenuItem(title: "Float Above Windows", action: #selector(togglePinAbove), keyEquivalent: "f")
        pin.target = self
        pin.state = UserDefaults.standard.bool(forKey: "SparkWidgetsPinnedAbove") ? .on : .off
        menu.addItem(pin)
        self.pinMenuItem = pin

        let showArch = NSMenuItem(title: "Show Engine / Architecture (Screenshot Mode)", action: #selector(toggleShowArchitecture), keyEquivalent: "e")
        showArch.target = self
        showArch.state = prefs.showArchitecture ? .on : .off
        menu.addItem(showArch)
        self.showArchMenuItem = showArch

        if #available(macOS 26.0, *) {
            let clearItem = NSMenuItem(title: "Clear Liquid Glass", action: #selector(toggleClearGlass), keyEquivalent: "g")
            clearItem.target = self
            clearItem.state = UserDefaults.standard.bool(forKey: "SparkWidgetsClearGlass") ? .on : .off
            menu.addItem(clearItem)
            self.clearGlassMenuItem = clearItem
        }

        let reset = NSMenuItem(title: "Reset Widget Positions", action: #selector(resetPositions), keyEquivalent: "r")
        reset.target = self
        menu.addItem(reset)

        let editCfg = NSMenuItem(title: "Edit Config (~/.config/spark-widgets/config.json)", action: #selector(openConfig), keyEquivalent: ",")
        editCfg.target = self
        menu.addItem(editCfg)

        let reloadCfg = NSMenuItem(title: "Reload Config", action: #selector(reloadConfig), keyEquivalent: "l")
        reloadCfg.target = self
        menu.addItem(reloadCfg)

        if webUIURL != nil {
            let web = NSMenuItem(title: "Open Web UI", action: #selector(openWebUI), keyEquivalent: "o")
            web.target = self
            menu.addItem(web)
        }

        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "Quit SparkWidgets", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        self.statusItem = item
    }

    @objc private func togglePinAbove() {
        let next = !UserDefaults.standard.bool(forKey: "SparkWidgetsPinnedAbove")
        UserDefaults.standard.set(next, forKey: "SparkWidgetsPinnedAbove")
        pinMenuItem?.state = next ? .on : .off
        for win in windows {
            win.applyPinMode(pinnedAbove: next)
            win.orderFrontRegardless()
        }
    }

    @objc private func toggleShowArchitecture() {
        prefs.toggleArchitecture()
        showArchMenuItem?.state = prefs.showArchitecture ? .on : .off
    }

    @objc private func toggleClearGlass() {
        let next = !UserDefaults.standard.bool(forKey: "SparkWidgetsClearGlass")
        UserDefaults.standard.set(next, forKey: "SparkWidgetsClearGlass")
        clearGlassMenuItem?.state = next ? .on : .off
        for win in windows {
            win.applyGlassStyle(clearGlass: next)
        }
    }

    @objc private func resetPositions() {
        let origins = defaultOrigins(count: windows.count)
        for (idx, win) in windows.enumerated() where idx < origins.count {
            win.resetPosition(to: origins[idx])
            win.orderFrontRegardless()
        }
    }

    @objc private func openConfig() {
        NSWorkspace.shared.open(ConfigStore.configURL)
    }

    @objc private func reloadConfig() {
        loadAndMountWidgets()
    }

    @objc private func openWebUI() {
        if let url = webUIURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
