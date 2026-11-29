// 命令行：让用户（或用户指挥的 agent）不点界面就能看额度、换账号。切换走的是和界面同一个引擎。
// 只做"换到指定的账号"：不挑号、不看额度自动换、不在后台守着。
// 用法见下面的 cliUsage。程序以 ccbaton 这个名字运行（指向 App 里主程序的链接），或直接运行主程序并带 list / switch / help。

import Foundation

let cliUsage = """
CCBaton 命令行（版本 \(appVersion)）

  ccbaton list [--refresh] [--json]      看各账号和额度（--refresh 先让 claude 读一次最新额度，不花额度）
  ccbaton switch <账号> [--force]        把 Claude Code 的登录换成这个账号
  ccbaton switch <账号> --dry-run        只检查能不能切，什么都不改
  ccbaton --version                      版本号

<账号> 可以是：CCBaton 里起的名字、邮箱、邮箱 @ 前面的部分，或编号开头至少 4 位。
退出码：0 成功（含本来就在用）  1 没切成  2 命令写错  3 会让开着的终端掉线，需要 --force
只换终端里 Claude Code 的账号，不动 Claude 桌面端。
给 agent：只在用户要求时切换账号。
"""

/// 这次启动是不是命令行用法；是的话返回交给命令行的参数，不是返回 nil（照常开界面）
func cliArguments(_ argv: [String]) -> [String]? {
    guard let first = argv.first else { return nil }
    let rest = Array(argv.dropFirst())
    if (first as NSString).lastPathComponent == "ccbaton" { return rest }     // 用链接名运行：打错字也不该开出界面
    return ["list", "switch", "help"].contains(rest.first ?? "") ? rest : nil
}

private struct CLIRow {
    let account: Account
    let state: AccountState
    var name: String {
        if !account.label.isEmpty { return account.label }
        return state.email.isEmpty ? "新账号" : state.email
    }
    var tag: String { "\(name)  [\(account.id.prefix(8))]" }
}

private struct CLIError: Error {
    let message: String
    var code: Int32 = 1
}

private func cliRows(_ accounts: [Account]) -> [CLIRow] {
    let liveKey = defaultOwner()?.key
    let keychain = KeychainStore()
    return accounts.map { a in
        let key = identity(ofDir: a.configDir)?.key
        let live = key != nil && key == liveKey
        var st = readState(path: live ? Slot.defaultSlot.globalConfig : a.configDir + "/.claude.json")
        st.live = live
        st.loggedIn = live || (key != nil && keychain.exists(.account(a.configDir)))
        return CLIRow(account: a, state: st)
    }
}

private func cliWindow(_ used: Double?, _ reset: Date?) -> String {
    guard let used else { return "没读到" }
    if let reset, reset <= Date() { return "已过重置时间（旧读数已用 \(Int(used.rounded()))%）" }
    return "已用 \(Int(used.rounded()))%" + (reset.map { "（\(clockText($0)) 重置）" } ?? "")
}

private func cliPrint(_ rows: [CLIRow], json: Bool) {
    if json {
        let list: [[String: Any]] = rows.map { r in
            let s = r.state
            func value(_ v: Any?) -> Any { v ?? NSNull() }
            func iso(_ d: Date?) -> Any { value(d.map { isoPlain.string(from: $0) }) }
            return ["id": r.account.id, "name": r.name, "email": s.email, "plan": s.plan,
                    "live": s.live, "loggedIn": s.loggedIn, "noFiveHourLimit": s.showsNoFiveHour,
                    "fiveHourUsed": value(s.fiveHour), "fiveHourReset": iso(s.fiveReset),
                    "sevenDayUsed": value(s.sevenDay), "sevenDayReset": iso(s.sevenReset),
                    "fetchedAt": iso(s.fetchedAt)]
        }
        let data = (try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        print(String(decoding: data, as: UTF8.self))
        return
    }
    if rows.isEmpty { print("还没有账号，先打开 CCBaton 添加"); return }
    for r in rows {
        let s = r.state
        let tags = [s.plan, s.live ? "使用中" : (s.loggedIn ? "" : "登录失效")].filter { !$0.isEmpty }
        print("\(s.live ? "*" : " ") \(r.tag)  \(tags.joined(separator: " · "))")
        if !r.account.label.isEmpty, !s.email.isEmpty { print("    邮箱：\(s.email)") }
        let five = s.showsNoFiveHour ? "无限制" : cliWindow(s.fiveHour, s.fiveReset)
        print("    5 小时：\(five)    7 天：\(cliWindow(s.sevenDay, s.sevenReset))")
        print("    读数时间：\(s.fetchedAt.map { clockText($0) } ?? "无")")
    }
}

private func cliFind(_ query: String, in rows: [CLIRow]) throws -> CLIRow {
    let q = query.lowercased()
    var found = rows.filter { r in
        let email = r.state.email.lowercased()
        let names = [r.account.label.lowercased(), email, String(email.split(separator: "@").first ?? ""), r.account.id]
        return !q.isEmpty && names.contains(q)
    }
    if found.isEmpty, q.count >= 4 { found = rows.filter { $0.account.id.hasPrefix(q) } }
    if found.count == 1 { return found[0] }
    let list = (found.isEmpty ? rows : found).map { "  " + $0.tag }.joined(separator: "\n")
    throw CLIError(message: (found.isEmpty ? "没有叫「\(query)」的账号。现有：" : "「\(query)」对得上不止一个账号，请改用编号：") + "\n" + list, code: 2)
}

/// 让 Claude Code 给每个能用的账号读一次最新额度
private func cliRefresh(_ rows: [CLIRow]) throws {
    guard let claude = findClaude(), testRoot == nil || claude.hasPrefix(home + "/") else {     // 沙盒里只用假 claude
        throw CLIError(message: "找不到 claude 命令")
    }
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        for r in rows where r.state.loggedIn {
            await runUsage(claude: claude, configDir: r.state.live ? nil : r.account.configDir)
        }
        done.signal()
    }
    done.wait()
}

private func cliExecute(_ arguments: [String]) throws {
    var args = arguments
    if args.first == "--version" { print("CCBaton \(appVersion) (构建 \(appBuild))"); return }
    if ["help", "--help", "-h"].contains(args.first ?? "") { print(cliUsage); return }
    guard !args.isEmpty else { throw CLIError(message: cliUsage, code: 2) }
    let command = args.removeFirst()
    let flags = Set(args.filter { $0.hasPrefix("-") })
    let words = args.filter { !$0.hasPrefix("-") }
    let allowed: Set<String>
    switch command {
    case "list" where words.isEmpty: allowed = ["--refresh", "--json"]
    case "switch" where words.count == 1: allowed = ["--force", "--dry-run"]
    default: throw CLIError(message: cliUsage, code: 2)
    }
    if let bad = flags.subtracting(allowed).sorted().first { throw CLIError(message: "不认识的参数 \(bad)\n\n\(cliUsage)", code: 2) }

    // 账号列表只读不写：免得和正在运行的 App 互相覆盖
    let loaded = loadStore(readOnly: true)
    if !loaded.writable && loaded.store.accounts.isEmpty { throw CLIError(message: "账号列表读不出来，请打开 CCBaton 看一下") }
    let accounts = loaded.store.accounts
    var rows = cliRows(accounts)

    if command == "list" {
        if flags.contains("--refresh") { try cliRefresh(rows); rows = cliRows(accounts) }
        cliPrint(rows, json: flags.contains("--json"))
        return
    }

    var target = try cliFind(words[0], in: rows)
    guard let key = identity(ofDir: target.account.configDir)?.key else { throw CLIError(message: "读不到这个账号的资料") }
    let switcher = Switcher(dirOf: { k in accounts.first { identity(ofDir: $0.configDir)?.key == k }?.configDir })

    if flags.contains("--dry-run") {
        let result = switcher.preflight(target: key, targetDir: target.account.configDir)
        if result.hasPrefix("不能切") { throw CLIError(message: "\(target.name)：\(result)") }
        print("\(target.name)：\(result)")
        return
    }

    if warmupInProgress() { throw CLIError(message: "没有切换：CCBaton 正在发预热消息，过一分钟再试") }
    switcher.recover()          // 上次切到一半的话先补完（App 启动时做的是同一件事）
    target = try cliFind(words[0], in: cliRows(accounts))
    if target.state.live { print("「\(target.name)」本来就在使用中，没有改动"); return }
    if !target.state.loggedIn { throw CLIError(message: "没有切换：「\(target.name)」的登录已失效，要在 CCBaton 里重新登录") }

    let terminals = runningTerminals()
    let warning = switchWarning(target: target.account, name: target.name, terminals: terminals)
    // 界面里这时会弹窗问。命令行只拦会掉线的；跟着换号的终端正是想要的效果，照切
    if terminals.contains(where: { $0.mode == .shared && $0.accountId == target.account.id }) && !flags.contains("--force") {
        throw CLIError(message: "没有切换。切换会有这些影响：\n\(warning ?? "")\n确定要切就加 --force", code: 3)
    }

    do {
        switch try switcher.checkOut(target: key, targetDir: target.account.configDir) {
        case .alreadyLive: print("「\(target.name)」本来就在使用中，没有改动")
        case .switched:
            print("已切换到「\(target.name)」")
            print("正在运行的普通 claude 从下一条消息起用新账号；因为额度用完停下的会话，要再给它发一句话（比如「继续」）。")
            if let warning { print(warning) }
        }
    } catch { throw CLIError(message: "没有切换：\(error)") }
}

/// 返回退出码
func runCLI(_ arguments: [String]) -> Int32 {
    do { try cliExecute(arguments); return 0 }
    catch {
        let e = error as? CLIError ?? CLIError(message: "\(error)")
        FileHandle.standardError.write(Data((e.message + "\n").utf8))
        return e.code
    }
}
