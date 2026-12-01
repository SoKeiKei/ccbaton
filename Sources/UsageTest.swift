import SwiftUI
import AppKit

// 用量统计的测试：假的会话日志（含流式重复行、没写完的行、符号链接共用的目录、1 小时缓存、没价格的模型），
// 核对去重、折算、缓存和汇总。只在沙盒里跑（必须设 CAB_TEST_ROOT）。

private func usageLine(id: String, model: String = "claude-sonnet-5-5", ts: String, i: Int, o: Int, r: Int = 0, w: Int = 0, w1: Int = 0, stop: Bool = true) -> String {
    let stopText = stop ? "\"end_turn\"" : "null"
    return #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"\#(id)","model":"\#(model)","stop_reason":\#(stopText),"usage":{"input_tokens":\#(i),"output_tokens":\#(o),"cache_read_input_tokens":\#(r),"cache_creation_input_tokens":\#(w),"cache_creation":{"ephemeral_1h_input_tokens":\#(w1)}}}}"#
}

@MainActor
func runUsageTest() -> Int32 {
    guard let root = testRoot else { print("必须设置 CAB_TEST_ROOT"); return 2 }
    var failed = 0
    func check(_ n: String, _ ok: Bool) { print(ok ? "  通过  " : "  失败  ", n); if !ok { failed += 1 } }
    _ = NSApplication.shared
    Model.readOnly = true
    let fm = FileManager.default
    let proj = root + "/.claude/projects/-demo"
    try? fm.createDirectory(atPath: proj + "/s1/subagents", withIntermediateDirectories: true)
    // 账号槽位的 projects 是指向默认位置的符号链接（真实机器上就是这样）
    let slot = supportDir + "/accounts/a1/config"
    try? fm.createDirectory(atPath: slot, withIntermediateDirectories: true)
    try? fm.createSymbolicLink(atPath: slot + "/projects", withDestinationPath: root + "/.claude/projects")

    print("— 读日志")
    let main = [
        usageLine(id: "m1", ts: "2026-11-30T10:00:00.000Z", i: 3, o: 1, r: 1000, w: 500, stop: false),     // 流式第一行
        usageLine(id: "m1", ts: "2026-11-30T10:00:05.000Z", i: 3, o: 200, r: 1000, w: 500),                // 完整的一行
        usageLine(id: "m2", model: "claude-opus-5-5", ts: "2026-11-30T11:00:00.000Z", i: 100, o: 50, w: 1000, w1: 400),
        usageLine(id: "m3", model: "mystery-model", ts: "2026-11-30T12:00:00.000Z", i: 10, o: 10),
        usageLine(id: "m4", model: "<synthetic>", ts: "2026-11-30T12:30:00.000Z", i: 5, o: 5),
        usageLine(id: "m5", ts: "2026-11-30T13:00:00.000Z", i: 0, o: 0),                                  // 什么都没计费
        #"{"type":"user","message":{"content":"output_tokens in text"}}"#,
        #"{"type":"assistant","timestamp":"2026-11-30T14:00:00.000Z","message":{"id":"cut","usage":{"output_tokens":9"#,   // 没写完
    ].joined(separator: "\n")
    try? main.write(toFile: proj + "/s1.jsonl", atomically: true, encoding: .utf8)
    // 子 agent 文件：m1 的复制（续聊会带上旧回复）+ 一条自己的
    let sub = [
        usageLine(id: "m1", ts: "2026-11-30T10:00:05.000Z", i: 3, o: 200, r: 1000, w: 500),
        usageLine(id: "s1", model: "claude-haiku-5-5", ts: "2026-11-29T09:00:00.000Z", i: 1000, o: 1000),
    ].joined(separator: "\n")
    try? sub.write(toFile: proj + "/s1/subagents/agent-1.jsonl", atomically: true, encoding: .utf8)

    let roots = UsageScanner.projectRoots()
    check("共用的 projects（符号链接）只算一份目录", roots.count == 1 && roots[0].hasSuffix("/.claude/projects"))
    let one = UsageScanner.parse(proj + "/s1.jsonl")
    check("同一条回复的流式重复行只留完整的那条（output 200）", one.filter { $0.id == "m1" }.count == 1 && one.first { $0.id == "m1" }?.o == 200)
    check("没价格的模型照样记下 token；<synthetic> 和全 0 的不算；没写完的行跳过", Set(one.map { $0.id }) == ["m1", "m2", "m3"])
    check("时间解析：2026-11-30T10:00:05Z = 1796032805", one.first { $0.id == "m1" }?.ts == 1_796_032_805)

    print("— 扫描和缓存")
    var cache = UsageScanner.scan(roots: roots, cache: UsageCache()) { _, _ in }
    check("两个文件都进了缓存", cache.files.count == 2)
    var all = UsageScanner.merge(cache)
    check("全库按 id 去重：m1 在两个文件里只算一次（共 m1 m2 m3 s1）", all.map { $0.id }.sorted() == ["m1", "m2", "m3", "s1"])
    let before = cache.files[proj + "/s1.jsonl"]!.mtime
    cache.files[proj + "/s1.jsonl"]!.recs = []                       // 缓存里故意清空：没变的文件不该重读
    let again = UsageScanner.scan(roots: roots, cache: cache) { _, _ in }
    check("文件没变就沿用缓存，不重读", again.files[proj + "/s1.jsonl"]!.recs.isEmpty && again.files[proj + "/s1.jsonl"]!.mtime == before)
    var grown = again
    try? (main + "\n" + usageLine(id: "m6", ts: "2026-11-30T11:30:00.000Z", i: 1, o: 1)).write(toFile: proj + "/s1.jsonl", atomically: true, encoding: .utf8)
    grown = UsageScanner.scan(roots: roots, cache: grown) { _, _ in }
    check("文件变了就整份重读，新回复进来", grown.files[proj + "/s1.jsonl"]!.recs.contains { $0.id == "m6" })
    try? fm.removeItem(atPath: proj + "/s1/subagents/agent-1.jsonl")
    let gone = UsageScanner.scan(roots: roots, cache: grown) { _, _ in }
    all = UsageScanner.merge(gone)
    check("日志文件被删掉后，已统计的记录仍保留", all.contains { $0.id == "s1" })

    print("— 价格")
    check("Sonnet 5.5 按 $2 / $10", UsagePricing.price(for: "claude-sonnet-5-5")?.input == 2 && UsagePricing.price(for: "claude-sonnet-5-5")?.output == 10)
    check("日期后缀、[1m]、前缀都能认", UsagePricing.price(for: "claude-opus-4-6-20260206")?.input == 5
          && UsagePricing.price(for: "claude-opus-5-5[1m]")?.output == 20 && UsagePricing.price(for: "anthropic/claude-haiku-4-5-20251001")?.input == 1)
    check("-thinking 之类的后缀退回基础型号", UsagePricing.price(for: "claude-opus-4-6-thinking")?.input == 5)
    check("没见过的模型：未计价，不猜", UsagePricing.price(for: "mystery-model") == nil && UsagePricing.price(for: "claude-opus-9") == nil)
    // m2：Opus 5.5 输入 100、输出 50、缓存写入 1000（其中 1 小时 400）
    // = (100×4 + 50×20 + 600×5 + 400×4×2) / 1e6 = (400+1000+3000+3200)/1e6 = 0.0076
    let m2 = all.first { $0.id == "m2" }!
    check("1 小时缓存写入按输入价 2 倍：0.0076 美元", abs(UsagePricing.cost(m2, UsagePricing.price(for: m2.m)!) - 0.0076) < 1e-9)

    print("— 汇总")
    let cal = Calendar(identifier: .gregorian)
    var utc = cal; utc.timeZone = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_796_040_000)                // 2026-11-30 12:00 UTC
    let day = UsageSummary.make(all, range: .today, now: now, calendar: utc)
    check("今天（UTC 11-30，12 点前）：m1 m2 m3 m6 四条", day.totals.requests == 4)
    check("今天按小时分桶", day.unit == .hour && day.buckets.count == 13)
    let week = UsageSummary.make(all, range: .week, now: now, calendar: utc)
    check("7 天：5 条，按天分桶 7 个", week.totals.requests == 5 && week.unit == .day && week.buckets.count == 7)
    check("没价格的模型列出来，费用不计入", week.unpriced == ["mystery-model"] && week.models.first { $0.model == "mystery-model" }?.totals.cost == 0)
    check("缓存命中率 = 命中 ÷（新增输入+缓存写入+命中）", {
        let t = week.totals; let d = t.input + t.cacheWrite + t.cacheRead
        return t.cacheHitRate == Double(t.cacheRead) / Double(d)
    }())
    let allRange = UsageSummary.make(all, range: .all, now: now, calendar: utc)
    check("全部：从第一条记录那天起", allRange.buckets.first?.date == utc.startOfDay(for: Date(timeIntervalSince1970: 1_795_910_400)))

    print("— 存盘和界面")
    let store = UsageStore.shared
    Model.readOnly = false
    let done = XCTWait.run { await store.scan() }
    check("扫描完成后有记录，缓存文件存盘（权限 0600）", done && !store.records.isEmpty
          && ((try? fm.attributesOfItem(atPath: supportDir + "/usage-cache.json")[.posixPermissions] as? Int) == 0o600))
    Model.readOnly = true
    let window = makeGlassWindow(title: "CCBaton 用量统计", floating: false) { UsageView(store: store, autoScan: false) }
    check("窗口能建出来，有合理的大小", window.frame.width > 500 && window.frame.height > 400)
    window.close()
    try? fm.removeItem(atPath: supportDir + "/usage-cache.json")
    print(failed == 0 ? "全部通过" : "有 \(failed) 项失败")
    return failed == 0 ? 0 : 1
}

/// 在同步的测试里等一个 async 任务（主线程上转 RunLoop 等）
@MainActor
enum XCTWait {
    static func run(timeout: TimeInterval = 30, _ work: @escaping @MainActor () async -> Void) -> Bool {
        var finished = false
        Task { @MainActor in await work(); finished = true }
        let end = Date().addingTimeInterval(timeout)
        while !finished && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return finished
    }
}
