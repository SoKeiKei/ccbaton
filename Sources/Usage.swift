import Foundation

// 用量统计的数据层：只读 Claude Code 自己写的会话日志（<配置目录>/projects/**/*.jsonl），
// 取每条回复的 token 数，按公开的 API 价格折算成美元。不碰登录、不联网、不经过代理。
//
// 做法参考 cc-switch（MIT）的"读会话日志"一路：
//   - 同一条回复（message.id）在日志里会因为流式输出写好几行：同文件内优先留带 stop_reason 的，否则留 output 最大的；
//   - 只要任何一类 token 大于 0 就算数（子 agent 的短请求常常只写了开头，缓存和输入照样计费）；
//   - 价格表按模型名归一化后匹配（去日期后缀、[1m]）；匹配不上的显示"未计价"，不猜。
// 和它不同的地方：每个文件的结果按（大小，修改时间）缓存，没变的文件不再读；全库按 id 再去一次重，
// 因为几个账号目录常常共用同一份 projects（符号链接），续聊的会话也会带上旧回复。

// MARK: - 数据

/// 一条回复的用量（已去重）
struct UsageRecord: Codable, Equatable {
    var id: String
    var ts: Int            // 回复时间，Unix 秒
    var m: String          // 模型
    var i: Int             // 新增输入
    var o: Int             // 输出
    var r: Int             // 缓存命中
    var w: Int             // 缓存写入（含 1 小时的）
    var w1: Int            // 其中按 1 小时有效期写入的
}

struct UsageFileEntry: Codable {
    var size: Int
    var mtime: Double
    var recs: [UsageRecord]
}

/// 存盘的缓存。日志文件被 Claude Code 清掉后，已统计的记录仍保留，历史不会缩水
struct UsageCache: Codable {
    var v = 1
    var files: [String: UsageFileEntry] = [:]
}

// MARK: - 价格

/// 每百万 token 的美元价格
struct UsagePrice {
    let input: Double, output: Double, cacheRead: Double, cacheWrite: Double
}

enum UsagePricing {
    /// 来源：cc-switch 内置价格表（它核对过官方标准价），不含 fast mode 和超长提示词的高档价。
    /// 新模型出来要在这里补；缺了的模型会显示"未计价"，token 数仍然统计。
    static let table: [String: UsagePrice] = [
        "claude-fable-5-2":  UsagePrice(input: 8,    output: 40, cacheRead: 0.20,  cacheWrite: 10),
        "claude-fable-5-1":  UsagePrice(input: 10,   output: 50, cacheRead: 0.25,  cacheWrite: 12.5),
        "claude-fable-5":    UsagePrice(input: 10,   output: 50, cacheRead: 1.00,  cacheWrite: 12.5),
        "claude-mythos-5-1": UsagePrice(input: 10,   output: 50, cacheRead: 0.25,  cacheWrite: 12.5),
        "claude-mythos-5":   UsagePrice(input: 10,   output: 50, cacheRead: 1.00,  cacheWrite: 12.5),
        "claude-opus-5-5":   UsagePrice(input: 4,    output: 20, cacheRead: 0.20,  cacheWrite: 5),
        "claude-opus-5":     UsagePrice(input: 5,    output: 25, cacheRead: 0.50,  cacheWrite: 6.25),
        "claude-opus-4-8":   UsagePrice(input: 5,    output: 25, cacheRead: 0.50,  cacheWrite: 6.25),
        "claude-opus-4-7":   UsagePrice(input: 5,    output: 25, cacheRead: 0.50,  cacheWrite: 6.25),
        "claude-opus-4-6":   UsagePrice(input: 5,    output: 25, cacheRead: 0.50,  cacheWrite: 6.25),
        "claude-opus-4-5":   UsagePrice(input: 5,    output: 25, cacheRead: 0.50,  cacheWrite: 6.25),
        "claude-opus-4-1":   UsagePrice(input: 15,   output: 75, cacheRead: 1.50,  cacheWrite: 18.75),
        "claude-opus-4":     UsagePrice(input: 15,   output: 75, cacheRead: 1.50,  cacheWrite: 18.75),
        "claude-sonnet-5-5": UsagePrice(input: 2,    output: 10, cacheRead: 0.10,  cacheWrite: 2.5),
        "claude-sonnet-5":   UsagePrice(input: 2,    output: 10, cacheRead: 0.20,  cacheWrite: 2.5),
        "claude-sonnet-4-6": UsagePrice(input: 3,    output: 15, cacheRead: 0.30,  cacheWrite: 3.75),
        "claude-sonnet-4-5": UsagePrice(input: 3,    output: 15, cacheRead: 0.30,  cacheWrite: 3.75),
        "claude-sonnet-4":   UsagePrice(input: 3,    output: 15, cacheRead: 0.30,  cacheWrite: 3.75),
        "claude-haiku-5-5":  UsagePrice(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125),
        "claude-haiku-4-5":  UsagePrice(input: 1,    output: 5,  cacheRead: 0.10,  cacheWrite: 1.25),
        "claude-3-5-sonnet": UsagePrice(input: 3,    output: 15, cacheRead: 0.30,  cacheWrite: 3.75),
        "claude-3-5-haiku":  UsagePrice(input: 0.80, output: 4,  cacheRead: 0.08,  cacheWrite: 1.0),
    ]

    /// 去掉 [1m]、日期后缀（-20251101）、前缀（anthropic/、us.anthropic.），转小写
    static func normalize(_ model: String) -> String {
        var s = model.lowercased()
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        if s.hasSuffix("[1m]") { s = String(s.dropLast(4)) }
        if let r = s.range(of: "claude-") { s = String(s[r.lowerBound...]) }
        if let r = s.range(of: #"-\d{8}(-v\d+:\d+)?$"#, options: .regularExpression) { s = String(s[..<r.lowerBound]) }
        return s
    }

    /// 精确匹配，否则取最长的前缀（claude-opus-4-6-thinking → claude-opus-4-6）。匹配不上返回 nil
    static func price(for model: String) -> UsagePrice? {
        let n = normalize(model)
        if let p = table[n] { return p }
        let hit = table.keys.filter { n.hasPrefix($0 + "-") }.max { $0.count < $1.count }
        return hit.flatMap { table[$0] }
    }

    /// 1 小时有效期的缓存写入按输入价的 2 倍收（5 分钟的才是表里的缓存写入价）
    static func cost(_ rec: UsageRecord, _ p: UsagePrice) -> Double {
        let w5 = max(0, rec.w - rec.w1)
        return (Double(rec.i) * p.input + Double(rec.o) * p.output + Double(rec.r) * p.cacheRead
                + Double(w5) * p.cacheWrite + Double(rec.w1) * p.input * 2) / 1_000_000
    }
}

// MARK: - 读日志

enum UsageScanner {
    /// 要扫的 projects 目录：默认位置、各账号槽位、独立终端的配置目录，加上环境变量指定的。
    /// 解开符号链接后去重（几个账号常常共用同一份 projects）
    static func projectRoots() -> [String] {
        var dirs = [home + "/.claude"]
        if testRoot == nil, let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !env.isEmpty { dirs.append(env) }
        let fm = FileManager.default
        for group in ["accounts", "terminals"] {
            let base = supportDir + "/" + group
            for id in (try? fm.contentsOfDirectory(atPath: base)) ?? [] { dirs.append("\(base)/\(id)/config") }
        }
        var seen = Set<String>(), roots: [String] = []
        for d in dirs {
            let url = URL(fileURLWithPath: d + "/projects").resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue, seen.insert(url.path).inserted else { continue }
            roots.append(url.path)
        }
        return roots
    }

    static func jsonlFiles(in roots: [String]) -> [(path: String, size: Int, mtime: Double)] {
        var out: [(String, Int, Double)] = []
        var seen = Set<String>()
        for root in roots {
            guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: root),
                                                          includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en where url.pathExtension == "jsonl" {
                let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
                guard v?.isRegularFile == true, seen.insert(url.path).inserted else { continue }
                out.append((url.path, v?.fileSize ?? 0, v?.contentModificationDate?.timeIntervalSince1970 ?? 0))
            }
        }
        return out
    }

    /// 日志里的时间 "2026-11-30T12:34:56.789Z" → Unix 秒（只认 Z 结尾的 UTC 时间）
    static func epoch(_ s: String) -> Int? {
        let u = Array(s.utf8)
        guard u.count >= 20 else { return nil }
        func num(_ a: Int, _ b: Int) -> Int? {
            var v = 0
            for k in a..<b { let c = Int(u[k]) - 48; if c < 0 || c > 9 { return nil }; v = v * 10 + c }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 7), let d = num(8, 10),
              let h = num(11, 13), let mi = num(14, 16), let se = num(17, 19),
              (1...12).contains(mo), (1...31).contains(d) else { return nil }
        let yy = mo <= 2 ? y - 1 : y
        let era = yy / 400, yoe = yy - era * 400
        let doy = (153 * ((mo + 9) % 12) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + se
    }

    private static func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

    /// 解析一个日志文件：只看带 "output_tokens" 的行，同一条回复留最完整的一行。
    /// 最后一行还没写完（JSON 不完整）就跳过，下次文件变了会整份重读
    static func parse(_ path: String) -> [UsageRecord] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return [] }
        var best: [String: (rec: UsageRecord, stopped: Bool)] = [:]
        let needle = Array("\"output_tokens\"".utf8)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let n = raw.count
            var pos = 0
            while pos < n {
                let nl = memchr(base + pos, 10, n - pos)
                let end = nl.map { base.distance(to: UnsafeRawPointer($0)) } ?? n
                let len = end - pos
                defer { pos = end + 1 }
                guard len > 20, memmem(base + pos, len, needle, needle.count) != nil,
                      let obj = try? JSONSerialization.jsonObject(with: Data(bytes: base + pos, count: len)) as? [String: Any],
                      let msg = obj["message"] as? [String: Any], let id = msg["id"] as? String,
                      let usage = msg["usage"] as? [String: Any], let model = msg["model"] as? String,
                      model != "<synthetic>", let ts = (obj["timestamp"] as? String).flatMap(epoch) else { continue }
                let w1 = int((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"])
                let rec = UsageRecord(id: id, ts: ts, m: model, i: int(usage["input_tokens"]), o: int(usage["output_tokens"]),
                                      r: int(usage["cache_read_input_tokens"]), w: int(usage["cache_creation_input_tokens"]), w1: w1)
                guard rec.i + rec.o + rec.r + rec.w > 0 else { continue }
                let stopped = msg["stop_reason"] is String
                if let old = best[id] {
                    let better = stopped != old.stopped ? stopped : rec.o > old.rec.o
                    if !better { continue }
                }
                best[id] = (rec, stopped)
            }
        }
        return best.values.map { $0.rec }.sorted { $0.ts < $1.ts }
    }

    /// 扫一遍：没变的文件沿用缓存，变了或新的重读。progress(已处理, 总数)
    static func scan(roots: [String], cache: UsageCache, progress: (Int, Int) -> Void) -> UsageCache {
        var next = cache
        let files = jsonlFiles(in: roots)
        let todo = files.filter { f in
            guard let e = cache.files[f.path] else { return true }
            return e.size != f.size || e.mtime != f.mtime
        }
        for (k, f) in todo.enumerated() {
            autoreleasepool {
                next.files[f.path] = UsageFileEntry(size: f.size, mtime: f.mtime, recs: parse(f.path))
            }
            if k % 25 == 0 { progress(k, todo.count) }
        }
        progress(todo.count, todo.count)
        return next
    }

    /// 全库按回复 id 去重，同一条留 output 最大的（流式没写完的那份最小）
    static func merge(_ cache: UsageCache) -> [UsageRecord] {
        var byId: [String: UsageRecord] = [:]
        for e in cache.files.values {
            for r in e.recs {
                if let old = byId[r.id], old.o >= r.o { continue }
                byId[r.id] = r
            }
        }
        return byId.values.sorted { $0.ts < $1.ts }
    }
}

// MARK: - 汇总

enum UsageRange: String, CaseIterable, Identifiable {
    case today = "今天", week = "7 天", month = "30 天", all = "全部"
    var id: String { rawValue }
}

enum UsageMetric: String, CaseIterable, Identifiable {
    case cost = "折算费用", tokens = "Token", requests = "请求数"
    var id: String { rawValue }
}

struct UsageTotals {
    var requests = 0, input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    var cost = 0.0
    var tokens: Int { input + output + cacheRead + cacheWrite }
    /// 缓存命中 ÷（新增输入 + 缓存写入 + 缓存命中）
    var cacheHitRate: Double? {
        let d = input + cacheWrite + cacheRead
        return d > 0 ? Double(cacheRead) / Double(d) : nil
    }
    mutating func add(_ r: UsageRecord, cost c: Double?) {
        requests += 1; input += r.i; output += r.o; cacheRead += r.r; cacheWrite += r.w
        cost += c ?? 0
    }
}

struct UsageBucket: Identifiable {
    var date: Date
    var totals = UsageTotals()
    var id: Date { date }
    func value(_ m: UsageMetric) -> Double {
        switch m { case .cost: return totals.cost; case .tokens: return Double(totals.tokens); case .requests: return Double(totals.requests) }
    }
}

struct UsageModelRow: Identifiable {
    var model: String
    var totals = UsageTotals()
    var priced: Bool
    var id: String { model }
}

struct UsageSummary {
    var totals = UsageTotals()
    var buckets: [UsageBucket] = []
    var unit: Calendar.Component = .day
    var models: [UsageModelRow] = []
    var unpriced: [String] = []

    static func make(_ records: [UsageRecord], range: UsageRange, now: Date = Date(), calendar cal: Calendar = .current) -> UsageSummary {
        let today = cal.startOfDay(for: now)
        let from: Date? = {
            switch range {
            case .today: return today
            case .week: return cal.date(byAdding: .day, value: -6, to: today)
            case .month: return cal.date(byAdding: .day, value: -29, to: today)
            case .all: return records.first.map { cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval($0.ts))) }
            }
        }()
        guard let from else { return UsageSummary() }
        let spanDays = cal.dateComponents([.day], from: from, to: today).day ?? 0
        let unit: Calendar.Component = range == .today ? .hour : (spanDays > 120 ? .month : .day)

        func bucketStart(_ d: Date) -> Date {
            switch unit {
            case .hour: return cal.dateInterval(of: .hour, for: d)?.start ?? d
            case .month: return cal.dateInterval(of: .month, for: d)?.start ?? d
            default: return cal.startOfDay(for: d)
            }
        }
        // 先铺满空桶，图上没数据的日子也有位置
        var buckets: [Date: UsageBucket] = [:]
        var t = bucketStart(from)
        let last = bucketStart(now)
        while t <= last {
            buckets[t] = UsageBucket(date: t)
            guard let nx = cal.date(byAdding: unit, value: 1, to: t) else { break }
            t = nx
        }
        var s = UsageSummary()
        s.unit = unit
        var rows: [String: UsageModelRow] = [:]
        var priceCache: [String: UsagePrice?] = [:]
        let fromTs = Int(from.timeIntervalSince1970), toTs = Int(now.timeIntervalSince1970)
        for r in records where r.ts >= fromTs && r.ts <= toTs {
            let price: UsagePrice?
            if let c = priceCache[r.m] { price = c } else { price = UsagePricing.price(for: r.m); priceCache[r.m] = .some(price) }
            let c = price.map { UsagePricing.cost(r, $0) }
            s.totals.add(r, cost: c)
            let b = bucketStart(Date(timeIntervalSince1970: TimeInterval(r.ts)))
            buckets[b, default: UsageBucket(date: b)].totals.add(r, cost: c)
            var row = rows[r.m] ?? UsageModelRow(model: r.m, priced: price != nil)
            row.totals.add(r, cost: c)
            rows[r.m] = row
        }
        s.buckets = buckets.values.sorted { $0.date < $1.date }
        s.models = rows.values.sorted { ($0.totals.cost, $0.totals.tokens) > ($1.totals.cost, $1.totals.tokens) }
        s.unpriced = s.models.filter { !$0.priced }.map { $0.model }
        return s
    }
}

// MARK: - 状态（界面用）

@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()
    @Published private(set) var records: [UsageRecord] = []
    @Published private(set) var scanning = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var lastScan: Date?
    private var cache = UsageCache()
    private var cacheURL: URL { URL(fileURLWithPath: supportDir + "/usage-cache.json") }

    /// 打开窗口时先把上次的缓存读出来，马上有数可看；再在后台扫新的
    func loadCache() {
        guard cache.files.isEmpty, let data = try? Data(contentsOf: cacheURL),
              let c = try? JSONDecoder().decode(UsageCache.self, from: data), c.v == 1 else { return }
        cache = c
        records = UsageScanner.merge(c)
    }

    func scan() async {
        guard !scanning else { return }
        scanning = true; done = 0; total = 0
        let roots = UsageScanner.projectRoots(), old = cache
        let result = await Task.detached(priority: .utility) { () -> UsageCache in
            UsageScanner.scan(roots: roots, cache: old) { d, t in
                Task { @MainActor in UsageStore.shared.report(d, t) }
            }
        }.value
        let changed = result.files.count != old.files.count
            || result.files.contains { old.files[$0.key]?.mtime != $0.value.mtime || old.files[$0.key]?.size != $0.value.size }
        cache = result
        if changed || records.isEmpty {
            let merged = await Task.detached(priority: .utility) { UsageScanner.merge(result) }.value
            records = merged
            if !Model.readOnly { save(result) }
        }
        lastScan = Date()
        scanning = false
    }

    private func report(_ d: Int, _ t: Int) { if scanning { done = d; total = t } }

    private func save(_ c: UsageCache) {
        guard let data = try? JSONEncoder().encode(c) else { return }
        try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
    }

    /// 测试用：直接放一批记录
    func setForTest(_ r: [UsageRecord]) { records = r; lastScan = Date() }
}

/// 命令行 --usagedump：真实日志，只读，不写缓存
@MainActor
func runUsageDump() -> Int32 {
    let started = Date()
    let cache = UsageScanner.scan(roots: UsageScanner.projectRoots(), cache: UsageCache()) { _, _ in }
    let all = UsageScanner.merge(cache)
    print("文件 \(cache.files.count) 个，回复 \(all.count) 条，用时 \(String(format: "%.1f", Date().timeIntervalSince(started))) 秒")
    for r in [UsageRange.today, .week, .month, .all] {
        let s = UsageSummary.make(all, range: r)
        let t = s.totals
        print("\(r.rawValue)：请求 \(t.requests)，token \(t.tokens)（输入 \(t.input) 输出 \(t.output) 命中 \(t.cacheRead) 写入 \(t.cacheWrite)），折算 \(usageCostText(t.cost))，命中率 \(t.cacheHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "—")")
        if r == .month { for m in s.models { print("    \(m.model)：\(m.totals.requests) 条，\(usageCostText(m.totals.cost))\(m.priced ? "" : "（未计价）")") } }
    }
    return 0
}
