import SwiftUI
import AppKit
import Charts

// 用量统计窗口：上面选时间范围，一排汇总，中间按时间的柱状图，下面按模型的明细。
// 费用只是按 API 公开价格折算的数字，订阅账号实际不按这个收费；窗口里写明了。
// 窗口大小打开时就定了（见 makeGlassWindow），所以各块高度都是固定的。

func usageCostText(_ v: Double) -> String {
    if v >= 1000 { return String(format: "$%.0f", v) }
    if v >= 100 { return String(format: "$%.1f", v) }
    return String(format: "$%.2f", v)
}

func usageCountText(_ n: Int) -> String {
    let v = Double(n)
    if v >= 1e9 { return String(format: "%.2fB", v / 1e9) }
    if v >= 1e6 { return String(format: "%.2fM", v / 1e6) }
    if v >= 1e4 { return String(format: "%.1fK", v / 1e3) }
    return NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
}

private func usageAxisText(_ v: Double, _ m: UsageMetric) -> String {
    switch m {
    case .cost: return v >= 100 ? String(format: "$%.0f", v) : (v >= 10 ? String(format: "$%.0f", v) : String(format: "$%.1f", v))
    case .tokens, .requests:
        if v >= 1e9 { return String(format: "%.0fB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.0fM", v / 1e6) }
        if v >= 1e3 { return String(format: "%.0fK", v / 1e3) }
        return String(format: "%.0f", v)
    }
}

private struct UsageStat: View {
    let title: String
    let value: String
    let sub: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Look.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
            Text(sub).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .card()
    }
}

struct UsageView: View {
    @ObservedObject var store: UsageStore
    var autoScan = true                      // 截图时关掉，用事先放好的数据
    @State private var range: UsageRange = .week
    @State private var metric: UsageMetric = .cost

    private var status: String {
        if store.scanning { return store.total > 0 ? "正在读取日志 \(store.done)/\(store.total)…" : "正在查找日志…" }
        guard let t = store.lastScan else { return "" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return "更新于 \(f.string(from: t))"
    }

    var body: some View {
        let s = UsageSummary.make(store.records, range: range)
        VStack(alignment: .leading, spacing: Look.groupGap) {
            HStack(spacing: 10) {
                Picker("时间范围", selection: $range) { ForEach(UsageRange.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 250)
                Spacer(minLength: 0)
                Text(status).font(Look.caption).foregroundStyle(.tertiary).lineLimit(1)
                Button { Task { await store.scan() } } label: {
                    if store.scanning { ProgressView().controlSize(.small).frame(width: 16, height: 16) }
                    else { Image(systemName: "arrow.clockwise").frame(width: 16, height: 16) }
                }
                .buttonStyle(.borderless).disabled(store.scanning).help("重新读取日志")
            }

            HStack(spacing: 10) {
                UsageStat(title: "折算费用", value: usageCostText(s.totals.cost), sub: "按 API 价格估算")
                UsageStat(title: "请求数", value: usageCountText(s.totals.requests), sub: "每条回复算一次")
                UsageStat(title: "Token", value: usageCountText(s.totals.tokens), sub: "输出 \(usageCountText(s.totals.output))")
                UsageStat(title: "缓存命中", value: s.totals.cacheHitRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                          sub: "命中 \(usageCountText(s.totals.cacheRead))")
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(range == .today ? "按小时" : (s.unit == .month ? "按月" : "按天")).font(Look.header).foregroundStyle(.secondary)
                    Spacer()
                    Picker("指标", selection: $metric) { ForEach(UsageMetric.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                }
                chart(s).frame(height: 150)
            }
            .padding(Look.rowH).card()

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("按模型").font(Look.header).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    Group { Text("请求"); Text("Token"); Text("折算费用") }
                        .font(Look.caption).foregroundStyle(.tertiary).frame(width: 70, alignment: .trailing)
                }
                .padding(.horizontal, Look.rowH).padding(.vertical, 8)
                RowDivider()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(s.models) { row in
                            HStack {
                                Text(row.model).font(Look.title).lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(usageCountText(row.totals.requests)).frame(width: 70, alignment: .trailing)
                                Text(usageCountText(row.totals.tokens)).frame(width: 70, alignment: .trailing)
                                Text(row.priced ? usageCostText(row.totals.cost) : "未计价")
                                    .foregroundStyle(row.priced ? Color.primary : Color.orange).frame(width: 70, alignment: .trailing)
                            }
                            .font(Look.title).monospacedDigit()
                            .padding(.horizontal, Look.rowH).padding(.vertical, 7)
                            RowDivider()
                        }
                        if s.models.isEmpty {
                            Text(store.scanning ? "正在读取…" : "这个时间范围里没有记录").font(Look.caption).foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                    }
                }
                .frame(height: 118)
            }
            .card()

            ReservedText(text: footnote(s), lines: 3)
        }
        .padding(Look.pad)
        .frame(width: 600)
        .task {
            guard autoScan else { return }
            store.loadCache()
            while !Task.isCancelled {
                await store.scan()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    @ViewBuilder private func chart(_ s: UsageSummary) -> some View {
        if s.totals.requests == 0 {
            Text(store.scanning ? "正在读取日志…" : "这个时间范围里没有记录")
                .font(Look.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Chart(s.buckets) { b in
                BarMark(x: .value("时间", b.date, unit: s.unit), y: .value(metric.rawValue, b.value(metric)))
                    .foregroundStyle(Color.accentColor.gradient).cornerRadius(2)
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                    switch s.unit {
                    case .hour: AxisValueLabel(format: .dateTime.hour())
                    case .month: AxisValueLabel(format: .dateTime.year(.twoDigits).month())
                    default: AxisValueLabel(format: .dateTime.month().day())
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { v in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                    AxisValueLabel { if let d = v.as(Double.self) { Text(usageAxisText(d, metric)) } }
                }
            }
        }
    }

    private func footnote(_ s: UsageSummary) -> String {
        var t = "只统计 Claude Code，数据来自本机会话日志。费用是按 API 公开价格折算的估算，订阅账号实际不按此收费。Claude Code 清理掉旧日志后，已统计过的记录仍保留在这里。"
        if !s.unpriced.isEmpty { t += "「未计价」的模型还没有价格，只统计了 Token。" }
        return t
    }
}

@MainActor
final class UsageController {
    static let shared = UsageController()
    private(set) var window: NSWindow?
    private var closeObserver: Any?

    func open() {
        if let w = window, w.isVisible { NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil); return }
        let w = makeGlassWindow(title: "CCBaton 用量统计", floating: false, scrollIfTall: true) { UsageView(store: .shared) }
        // 关窗口就丢掉整个界面，里面每分钟读一次日志的循环也跟着停
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.window = nil }
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        window = w
    }
}

// MARK: - 截图用的演示数据（README 截图用，不是真实用量）

func usageDemoRecords(now: Date = Date()) -> [UsageRecord] {
    var out: [UsageRecord] = []
    var seed: UInt64 = 7
    func rnd(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
    let cal = Calendar.current
    let today = cal.startOfDay(for: now)
    // (模型, 占比权重, 输入, 输出, 缓存命中, 缓存写入)
    let mix: [(String, Int, Int, Int, Int, Int)] = [
        ("claude-opus-5-5", 5, 40, 900, 70_000, 3_000),
        ("claude-sonnet-5-5", 4, 60, 700, 50_000, 2_500),
        ("claude-haiku-5-5", 1, 300, 400, 8_000, 1_000),
    ]
    for back in 0..<75 {
        let day = cal.date(byAdding: .day, value: -back, to: today)!
        let weekend = cal.isDateInWeekend(day)
        let load = (weekend ? 10 : 45) + rnd(30) + (back < 7 ? 15 : 0)
        for k in 0..<load {
            var pick = rnd(10), m = mix[0]
            for c in mix { if pick < c.1 { m = c; break }; pick -= c.1 }
            let sec = 9 * 3600 + (k * 37 + rnd(600)) % (11 * 3600)
            let ts = Int(day.timeIntervalSince1970) + sec
            if ts > Int(now.timeIntervalSince1970) { continue }
            out.append(UsageRecord(id: "demo-\(back)-\(k)", ts: ts, m: m.0, i: m.2 / 2 + rnd(m.2), o: m.3 / 2 + rnd(m.3),
                                   r: m.4 / 2 + rnd(m.4), w: m.5 / 2 + rnd(m.5), w1: 0))
        }
    }
    return out.sorted { $0.ts < $1.ts }
}
