import Foundation

// 登录过期的检查，和"同一个号添加了两次"的合并。
//
// 为什么要有：登录过期的账号如果正好是在用的那个（登录在默认位置），以前永远被当成"已登录"，
// 不会出现"重新登录"；用户只好用"添加账号"再登录一次，同一个邮箱就成了列表里的两条，两条都显示"使用中"、额度一样。

/// 这个账号的登录还能不能用、什么时候到期。nil = 查不出来（钥匙串锁着等），别下结论
func loginInfo(dir: String, live: Bool, store: KeychainStore = KeychainStore()) -> (usable: Bool, expires: Date?)? {
    do {
        let s = live ? try readLogin(store, .defaultSlot) : (try readLogin(store, .account(dir)) ?? readLogin(store, backupSlot(dir)))
        guard let s else { return (false, nil) }
        return (true, loginExpiry(s).map { Date(timeIntervalSince1970: Double($0) / 1000) })
    } catch { return nil }
}
func loginUsable(dir: String, live: Bool, store: KeychainStore = KeychainStore()) -> Bool? {
    loginInfo(dir: dir, live: live, store: store)?.usable
}

/// 登录还剩多少时间就开始提醒
let loginNoticeDays = 3

/// 到期提醒的文字：还剩多久不用提醒（或已经过期）返回 nil
/// short：地方窄时（列表、小组件）用短的说法
func loginExpiryText(_ expires: Date?, now: Date = Date(), short: Bool = false) -> String? {
    guard let expires else { return nil }
    let left = expires.timeIntervalSince(now)
    guard left > 0, left <= Double(loginNoticeDays) * 86400 else { return nil }
    let days = Int((left / 86400).rounded(.up))
    if short { return left < 86400 ? "登录剩不到 1 天" : "登录剩 \(days) 天" }
    return left < 86400 ? "登录不到 1 天就到期" : "登录约 \(days) 天后到期"
}

private struct Candidate {
    let secret: Secret
    let slot: Slot
    let stamp: Int64           // access token 的到期时间：越大越是最近一次登录/刷新的
    let owner: Account?        // 这份登录放在哪个账号的目录里（默认位置为 nil）
}

extension Model {
    /// 查一遍登录有没有过期，再合并重复的账号。force 为 false 时，查钥匙串最多 5 分钟一次（合并不受限，它不读钥匙串）
    func checkLogins(force: Bool) async {
        guard !Model.readOnly else { return }
        if force || lastLoginCheck.map({ Date().timeIntervalSince($0) > 300 }) ?? true {
            lastLoginCheck = Date()
            let jobs = store.accounts.compactMap { a -> (String, String, Bool)? in
                guard let st = states[a.id], st.live || st.loggedIn || st.expired else { return nil }     // 压根没登录过的不用查
                return (a.id, a.configDir, st.live)
            }
            let found = await Task.detached { () -> [String: (usable: Bool, expires: Date?)] in
                let kc = KeychainStore()
                var out: [String: (usable: Bool, expires: Date?)] = [:]
                for (id, dir, live) in jobs { if let info = loginInfo(dir: dir, live: live, store: kc) { out[id] = info } }
                return out
            }.value
            for (id, info) in found {                      // 查不出来的（钥匙串锁着）保留上次的结论
                if info.usable { expiredIds.remove(id) } else { expiredIds.insert(id) }
                loginExpiries[id] = info.usable ? info.expires : nil
            }
        }
        let notes = mergeDuplicates()
        if let last = notes.last { notice = last; showToast("已合并重复的账号") }
        reloadStates()
        checkExpiryAlerts()
    }

    /// 登录快到期时弹一次系统通知（还剩 3 天内一次、24 小时内再一次）
    func checkExpiryAlerts() {
        guard expiryRemindOn, Alerter.enabled else { return }
        var done = Set(store.alerted ?? [])
        var changed = false
        for a in store.accounts {
            guard let st = states[a.id], st.loggedIn, let t = st.loginExpires, let text = loginExpiryText(t) else { continue }
            let tier = t.timeIntervalSinceNow < 86400 ? 1 : 3
            let key = "\(a.id)|login|\(Int(t.timeIntervalSince1970))|\(tier)"
            guard !done.contains(key) else { continue }
            done.insert(key); changed = true
            Alerter.post(title: "CCBaton：登录快到期了", body: "「\(shortDisplayName(a))」\(text.dropFirst(2))。到期前在 CCBaton 里右键它的卡片选「重新登录」，免得到时候切不过去。")
        }
        if changed { store.alerted = done.sorted(); save() }
    }

    /// 卡片、列表、小组件上的到期提醒文字（开关关了、没到提醒期、已经失效的都是 nil）
    func loginNote(_ a: Account, short: Bool = false) -> String? {
        guard expiryRemindOn, let st = states[a.id], st.loggedIn else { return nil }
        return loginExpiryText(st.loginExpires, short: short)
    }

    /// 同一个号（同一个邮箱）在列表里有两条：合并成排在前面的那条，名字、续期日、备注、排序都用它的，登录用最新的那份。
    /// 返回说明文字（合并了谁）。出问题的留着不动、写进说明。
    @discardableResult
    func mergeDuplicates() -> [String] {
        guard !Model.readOnly, !switching, warming == nil, !refreshing, desktopFlow == nil else { return [] }
        var groups: [String: [Account]] = [:]
        for a in store.accounts { if let k = identity(ofDir: a.configDir)?.key { groups[k, default: []].append(a) } }
        var notes: [String] = []
        for (key, members) in groups.sorted(by: { $0.key < $1.key }) where members.count > 1 {
            let keeper = members[0]
            if let n = mergeGroup(key: key, keeper: keeper, dups: Array(members.dropFirst())) { notes.append(n) }
        }
        return notes
    }

    private func mergeGroup(key: String, keeper: Account, dups: [Account]) -> String? {
        let kc = KeychainStore()
        let def = Slot.defaultSlot
        let homeIsDefault = defaultOwner()?.key == key
        func candidate(_ slot: Slot, _ owner: Account?) -> Candidate? {
            guard let s = (try? readLogin(kc, slot)) ?? nil else { return nil }
            let stamp = ((s["claudeAiOauth"] as? [String: Any])?["expiresAt"] as? NSNumber)?.int64Value ?? 0
            return Candidate(secret: s, slot: slot, stamp: stamp, owner: owner)
        }
        // 候选：默认位置（登录就在这个号上时）、每条的自己的钥匙串槽位。同样新就按这个顺序取前面的
        var cands: [Candidate] = []
        if homeIsDefault, let c = candidate(def, nil) { cands.append(c) }
        for a in [keeper] + dups { if let c = candidate(.account(a.configDir), a) { cands.append(c) } }
        guard let best = cands.reduce(nil as Candidate?, { cur, c in cur == nil || c.stamp > cur!.stamp ? c : cur }) else { return nil }

        // 刚加的那条可能还在终端里登录中（资料写了、登录还没写完）：等一等，别在这时候动它
        let recent = dups.contains { d in
            guard candidate(.account(d.configDir), d) == nil,
                  let m = (try? FileManager.default.attributesOfItem(atPath: d.configDir + "/.claude.json"))?[.modificationDate] as? Date else { return false }
            return Date().timeIntervalSince(m) < 90
        }
        if recent { return nil }

        do {
            let atHome = homeIsDefault ? best.owner == nil : best.owner?.id == keeper.id
            if !atHome {
                let source = best.owner
                let profile = source.flatMap { readProfile(Slot.account($0.configDir).globalConfig) }
                let acc = profile?["oauthAccount"] as? [String: Any]
                if homeIsDefault {
                    let l = try RefreshLocks(def); defer { l.a.release(); l.b.release() }
                    let lock = try storageLock(def); defer { lock.release() }
                    let now = try kc.read(def)
                    try writeVerified(kc, def, merge(base: now, account: best.secret), failed: "写入合并后的登录读回不一致，没有合并")
                    if var acc { acc["profileFetchedAt"] = Int64(Date().timeIntervalSince1970 * 1000); try writeProfile(def.globalConfig, account: acc, usage: profile?["cachedUsageUtilization"]) }
                } else {
                    let slot = Slot.account(keeper.configDir)
                    let l = try RefreshLocks(slot); defer { l.a.release(); l.b.release() }
                    let lock = try storageLock(slot); defer { lock.release() }
                    let now = try kc.read(slot)
                    try writeVerified(kc, slot, merge(base: now, account: best.secret), failed: "写入合并后的登录读回不一致，没有合并")
                    if let acc { try writeProfile(slot.globalConfig, account: acc, usage: profile?["cachedUsageUtilization"]) }
                }
            }
            // 同一个号的令牌只留一份：登录用了默认位置时，原来各条自己槽位里的去掉（两份会各自刷新、互相作废）
            if homeIsDefault {
                for a in [keeper] + dups {
                    let s = Slot.account(a.configDir)
                    if let old = try kc.read(s), hasLogin(old) { try? stripAccountKeys(kc, s, old) }
                }
            }
        } catch { return "「\(shortDisplayName(keeper))」添加了两次，合并失败：\(error)。可以先移除多出来的那条" }

        var removed = 0
        for d in dups {
            // 备注、续期日只在原来那条没有时才补上
            if let i = store.accounts.firstIndex(where: { $0.id == keeper.id }), let j = store.accounts.firstIndex(where: { $0.id == d.id }) {
                if store.accounts[i].renewalDay == nil { store.accounts[i].renewalDay = store.accounts[j].renewalDay }
                if store.accounts[i].note == nil { store.accounts[i].note = store.accounts[j].note }
                if store.accounts[i].label.isEmpty { store.accounts[i].label = store.accounts[j].label }
            }
            if removeAccount(d) == nil { removed += 1 }
        }
        expiredIds.remove(keeper.id)
        lastRun[keeper.id] = nil
        save()
        return removed == 0 ? nil : "「\(shortDisplayName(keeper))」添加了两次，已合并成一个，登录用的是最新的那份"
    }
}
