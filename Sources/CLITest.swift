// 命令行的沙盒测试：只有设了 CAB_TEST_ROOT 才会运行。假账号、假目录，钥匙串条目名带 CABTEST。
// 每一步都真的另起一个本程序的进程，像用户那样运行命令。
// 用法：CAB_TEST_ROOT=/某个空目录 CCBaton --clitest

import Foundation

func runCLITest() -> Int32 {
    guard let root = testRoot, !root.isEmpty, let binary = Bundle.main.executablePath else {
        print("拒绝运行：必须设置 CAB_TEST_ROOT，避免动到真实登录"); return 2
    }
    var failed = 0
    func check(_ name: String, _ ok: Bool) { print(ok ? "  通过  " : "  失败  ", name); if !ok { failed += 1 } }
    let fm = FileManager.default
    let kc = KeychainStore()
    let aDir = root + "/accounts/a/config", bDir = root + "/accounts/b/config"
    let link = root + "/bin/ccbaton"
    var sleeper: Process?

    func cleanup() {
        for s in [Slot.defaultSlot, .account(aDir), .account(bDir), .account(aDir + ".prev"), .account(bDir + ".prev")] { try? kc.delete(s) }
        kc.deleteBackup()
        sleeper?.terminate()
    }
    func writeText(_ path: String, _ text: String) {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }
    func writeJSON(_ path: String, _ obj: Any) {
        writeText(path, String(decoding: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data(), as: UTF8.self))
    }
    func profile(_ n: String) -> [String: Any] {
        ["oauthAccount": ["accountUuid": "u\(n)", "organizationUuid": "org\(n)", "emailAddress": "\(n.lowercased())@test.com", "organizationType": "claude_pro"]]
    }
    func secret(_ n: String) -> Secret {
        ["claudeAiOauth": ["accessToken": "\(n)-acc", "refreshToken": "\(n)-ref", "refreshTokenExpiresAt": 9_999_999_999_999], "organizationUuid": "org\(n)"]
    }
    func live() -> String { ((try? kc.read(.defaultSlot))?["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String ?? "" }

    var output = ""
    func run(_ arguments: [String], via program: String? = nil) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program ?? link)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        output = String(decoding: data, as: UTF8.self)
        return p.terminationStatus
    }

    cleanup()
    try? fm.removeItem(atPath: root)
    try? fm.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: root + "/.claude", withIntermediateDirectories: true)
    try? fm.createSymbolicLink(atPath: link, withDestinationPath: binary)
    writeJSON(aDir + "/.claude.json", profile("A"))
    writeJSON(bDir + "/.claude.json", profile("B"))
    writeJSON(root + "/.claude.json", profile("A"))
    do {
        try writeStore(Store(accounts: [Account(id: "aaaa1111", label: "甲", configDir: aDir),
                                        Account(id: "bbbb2222", label: "乙", configDir: bDir)], workDir: root))
        try kc.write(.defaultSlot, secret("A"))
        try kc.write(.account(bDir), secret("B"))
    } catch { print("准备数据失败：\(error)"); return 1 }
    let storeBefore = try? Data(contentsOf: storeURL)

    print("命令怎么认出来")
    check("用链接名运行时，什么参数都走命令行", cliArguments(["/x/bin/ccbaton"]) == [] && cliArguments(["ccbaton", "lsit"]) == ["lsit"])
    check("直接运行主程序带 list / switch / help 走命令行", cliArguments(["/x/CCBaton", "switch", "甲"]) == ["switch", "甲"])
    check("直接运行主程序的其他情况照常开界面或走原有参数", cliArguments(["/x/CCBaton"]) == nil && cliArguments(["/x/CCBaton", "--selftest"]) == nil)

    print("版本和帮助")
    var code = run(["--version"])
    check("链接运行的版本号和 App 一致（\(appVersion)）", code == 0 && appVersion != "dev" && output.hasPrefix("CCBaton \(appVersion) "))
    code = run(["help"])
    check("help 写着版本号和\u{201C}只在用户要求时切换\u{201D}", code == 0 && output.contains(appVersion) && output.contains("只在用户要求时切换"))
    check("不带参数、打错命令：退出码 2", run([]) == 2 && run(["lsit"]) == 2)
    check("switch 不写账号：退出码 2，没有切（不会自己挑号）", run(["switch"]) == 2 && live() == "A-ref")

    print("查看")
    code = run(["list"])
    check("list 列出两个账号", code == 0 && output.contains("甲") && output.contains("乙"))
    check("输出里没有令牌", !output.contains("-ref") && !output.contains("-acc"))
    code = run(["list", "--json"])
    let json = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]]
    check("list --json 能解析，标出在用的账号", code == 0 && json?.count == 2 && json?.first?["live"] as? Bool == true && !output.contains("-ref"))
    code = run(["list"], via: binary)
    check("直接运行主程序也能用", code == 0 && output.contains("乙"))
    let called = root + "/claude-calls"
    writeText(root + "/.local/bin/claude", "#!/bin/sh\necho \"${CLAUDE_CONFIG_DIR:-default}\" >> '\(called)'\n")
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root + "/.local/bin/claude")
    code = run(["list", "--refresh"])
    let calls = ((try? String(contentsOfFile: called, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check("--refresh 让 claude 给两个账号各读一次（在用的走默认位置）", code == 0 && calls == ["default", bDir])

    print("切换")
    code = run(["switch", "乙", "--dry-run"])
    check("--dry-run 说能切，什么都没改", code == 0 && output.contains("可以切") && live() == "A-ref")
    check("没有这个账号：退出码 2", run(["switch", "丙"]) == 2 && live() == "A-ref")
    check("不认识的参数：退出码 2，没有切", run(["switch", "乙", "--yes"]) == 2 && live() == "A-ref")

    writeText(supportDir + "/warming", "\(getpid())")
    code = run(["switch", "乙"])
    check("App 正在预热时不切", code == 1 && output.contains("预热") && live() == "A-ref")
    writeText(supportDir + "/warming", "999999")        // 留下记号的程序已经不在了

    let s = Process()
    s.executableURL = URL(fileURLWithPath: "/bin/sleep"); s.arguments = ["60"]
    try? s.run(); sleeper = s
    writeText(runningDir + "/\(s.processIdentifier)", "shared|bbbb2222")
    code = run(["switch", "乙"])
    check("会让终端掉线：退出码 3，没有切", code == 3 && output.contains("掉线") && live() == "A-ref")
    code = run(["switch", "乙", "--force"])
    check("--force 切到乙（过期的预热记号不碍事）", code == 0 && live() == "B-ref" && defaultOwner()?.key == "uB:orgB")
    s.terminate(); s.waitUntilExit()

    code = run(["switch", "b@test.com"])
    check("本来就在使用：退出码 0", code == 0 && output.contains("本来就在使用中"))
    code = run(["switch", "aaaa"])
    check("用编号开头切回甲", code == 0 && live() == "A-ref")
    try? kc.delete(.account(bDir))
    code = run(["switch", "乙"])
    check("目标没有登录：退出码 1，没有切", code == 1 && live() == "A-ref")
    check("从头到尾没有改过账号列表", (try? Data(contentsOf: storeURL)) == storeBefore)

    cleanup()
    print(failed == 0 ? "\n全部通过" : "\n有 \(failed) 项失败")
    return failed == 0 ? 0 : 1
}
