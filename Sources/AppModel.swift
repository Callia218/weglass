import Foundation
import Combine

/// worse_query 的原始返回码说明。
private func describeWorseQuery(_ code: Int64) -> String {
    switch code {
    case -1: return "consume failed"
    case -2: return "API missing（系统不支持）"
    case -3: return "query create failed"
    case -4: return "symlink failed"
    case -5: return "query rejected（containermanagerd 拒绝查询）"
    case -6: return "no token（containermanagerd 拒绝签发令牌）"
    case -255: return "target missing（目标路径不存在）"
    default: return code >= 0 ? "成功" : "\(code)"
    }
}

/// 目标实验 key。微信 8.0.81 反汇编确认：
/// `+[WCUIConfig isLiquidGlassRedesignEnabled]` 在非 Duo 设备上回落到
/// `[[WCLiquidGlassRedesignState sharedState] enabled]`，该值在每次冷启动进入主界面时
/// 由 `[[WCExpt externalIMP] getExpt:key withBoolDef:NO]` 重新读取。
enum ExptTarget: String, CaseIterable, Identifiable, Sendable {
    case liquidGlass
    case duoSearch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liquidGlass: "液态玻璃主开关"
        case .duoSearch: "Duo 搜索新样式"
        }
    }

    var key: String {
        switch self {
        case .liquidGlass: WCExptKeyLiquidGlass
        case .duoSearch: WCExptKeyDuoSearch
        }
    }

    var note: String {
        switch self {
        case .liquidGlass:
            "控制标签栏、返回控件、输入框等是否走悬浮玻璃样式。这是主开关。"
        case .duoSearch:
            "只影响搜索页的 Duo 新样式，且要求 supportPhoneLandscapeUI（直板机为否），"
            + "在直板机上很可能不生效。"
        }
    }
}

/// 跨线程传递用的值类型快照。ObjC 的 WCExptHit 不满足 Sendable，所以在这里转一道。
struct HitInfo: Identifiable, Sendable {
    let id: String
    let fileName: String
    let filePath: String
    let key: String
    let keyOffset: UInt
    let currentValue: String?
    let valueOffset: UInt
    let valueLength: UInt
    let candidateCount: UInt
    let context: String?

    init(_ hit: WCExptHit) {
        id = "\(hit.fileName)#\(hit.keyOffset)"
        fileName = hit.fileName
        filePath = hit.filePath
        key = hit.key
        keyOffset = hit.keyOffset
        currentValue = hit.currentValue
        valueOffset = hit.valueOffset
        valueLength = hit.valueLength
        candidateCount = hit.candidateCount
        context = hit.context
    }

    /// 还原成 ObjC 对象，供改写接口使用。
    func makeHit() -> WCExptHit {
        let hit = WCExptHit()
        hit.fileName = fileName
        hit.filePath = filePath
        hit.key = key
        hit.keyOffset = keyOffset
        hit.currentValue = currentValue
        hit.valueOffset = valueOffset
        hit.valueLength = valueLength
        hit.candidateCount = candidateCount
        hit.context = context
        return hit
    }
}

@MainActor
final class AppModel: ObservableObject {
    // 诊断
    @Published var systemDescription = ""
    @Published var sandboxReady = false
    @Published var exptDirectories: [String] = []
    /// 完整扫描确认没有 mmexpt 时，微信的账号缓存目录候选。
    @Published var candidateDirectories: [String] = []
    @Published var selectedDirectory: String?

    // 开关
    @Published var target: ExptTarget = .liquidGlass
    @Published var hits: [HitInfo] = []
    @Published var switchOn = false
    @Published var switchStatus = "尚未读取状态"
    @Published var switchLoaded = false

    // 备份
    @Published var backups: [String] = []

    // 日志与状态
    @Published var log = ""
    @Published var busy = false
    @Published var lastError: String?

    init() {
        let info = ProcessInfo.processInfo
        systemDescription = "\(info.operatingSystemVersionString) · \(Self.deviceModel())"
        refreshBackups()
    }

    private static func deviceModel() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    // MARK: - 日志

    private func append(_ text: String) {
        if !log.isEmpty { log += "\n" }
        log += text
    }

    private func appendSection(_ title: String, _ body: String) {
        append("── \(title) ──")
        append(body.isEmpty ? "(空)" : body)
    }

    func clearLog() {
        log = ""
        lastError = nil
    }

    // MARK: - 诊断

    /// 探测 App Group 与沙盒扩展是否可用。
    ///
    /// 注意：不能用「自己组的 Library/Caches」当目标。worse_query 的做法是先删掉它、
    /// 再把它换成指向 target 的符号链接；target 指向自己会形成自引用，
    /// containermanagerd 解析不出有效路径，就不签发令牌（返回 -6 no token）。
    /// 所以这里直接拿真实目标（微信数据容器）来测，并遍历所有可用的 App Group。
    func probeSandbox() async {
        busy = true
        defer { busy = false }
        let result: (Bool, String) = await Task.detached {
            var lines: [String] = []
            let groups = WCEntitledAppGroups()
            lines.append("签名里的 App Group（\(groups.count) 个）：")
            for g in groups { lines.append("  \(g)") }
            guard let resolved = WCResolvedAppGroup() else {
                lines.append("")
                lines.append("没有可用的 App Group，沙盒扩展无法申请。")
                lines.append("请确认签名时保留了 App Groups 能力。")
                return (false, lines.joined(separator: "\n"))
            }
            lines.append("选用：\(resolved)")

            var diag: NSString?
            let container = WCWeChatDataContainer(&diag)
            lines.append("")
            lines.append("── 微信容器探测 ──")
            lines.append((diag as String? ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            if container == nil {
                lines.append("未找到微信容器，请确认微信已安装。")
            }

            // 对照组：本 App 自己的容器，本来就该有权限。
            // 如果连这些都拿不到令牌，说明令牌签发机制整体失效（漏洞已修补）；
            // 如果对照组成功、只有逃逸目标失败，说明只是「符号链接逃逸」这一环被堵。
            var ownTargets: [String] = []
            if let groupURL = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: resolved) {
                ownTargets.append(groupURL.path)
            }
            ownTargets.append(NSHomeDirectory())

            lines.append("")
            lines.append("── 对照组：本 App 自己的容器（本就应有权限）──")
            var ownOK = false
            for target in ownTargets {
                for alt in [false, true] {
                    let handle = worse_query(target, resolved, alt, false)
                    lines.append("  \(target)")
                    lines.append("    \(alt ? "alt" : "std") → \(handle) \(describeWorseQuery(handle))")
                    if handle >= 0 {
                        worse_query_release(handle)
                        ownOK = true
                    }
                }
            }

            // 对照组 B：已知可以正常签发令牌的系统路径。
            // 用来确认「本 App 的 worse_query 到底能不能签发任何令牌」。
            let systemTargets = [
                "/private/var/containers/Data/System",
                "/private/var/db/lsd",
                "/private/var/mobile/Containers/Data/InternalDaemon",
            ]
            lines.append("")
            lines.append("── 对照组 B：系统路径 ──")
            var systemOK = false
            for target in systemTargets {
                for alt in [false, true] {
                    let handle = worse_query(target, resolved, alt, false)
                    lines.append("  \(target)")
                    lines.append("    \(alt ? "alt" : "std") → \(handle) \(describeWorseQuery(handle))")
                    if handle >= 0 {
                        worse_query_release(handle)
                        systemOK = true
                    }
                }
            }

            var targets: [String] = []
            if let container {
                targets.append((container as NSString).appendingPathComponent("Library/Caches"))
                targets.append(container)
            }
            targets.append("/private/var/mobile/Containers/Data/Application")

            lines.append("")
            lines.append("── 目标：微信 App 数据容器 ──")
            var escapeOK = false
            let candidateGroups = groups.isEmpty ? [resolved] : groups
            for target in targets {
                lines.append("目标：\(target)")
                for g in candidateGroups {
                    for alt in [false, true] {
                        let handle = worse_query(target, g, alt, false)
                        lines.append("  [\(g)] \(alt ? "alt" : "std") → \(handle) \(describeWorseQuery(handle))")
                        if handle >= 0 {
                            worse_query_release(handle)
                            escapeOK = true
                        }
                    }
                }
            }

            lines.append("")
            lines.append("── 结论 ──")
            lines.append("本 App 自己的容器：\(ownOK ? "✅ 可签发" : "❌ 不可签发")")
            lines.append("系统路径：\(systemOK ? "✅ 可签发" : "❌ 不可签发")")
            lines.append("微信 App 容器：\(escapeOK ? "✅ 可签发" : "❌ 不可签发")")
            if escapeOK {
                lines.append("→ 沙盒逃逸可用，可以继续。")
            } else if systemOK {
                lines.append("→ 本 App 能签发令牌，但签不了 App 数据容器。")
                lines.append("  需要换目标路径策略。")
            } else if ownOK {
                lines.append("→ 只能签给自己的容器，符号链接逃逸这一环被堵。")
            } else {
                lines.append("→ 令牌签发整体不可用，检查本 App 的签名与 entitlements。")
            }
            return (escapeOK, lines.joined(separator: "\n"))
        }.value

        sandboxReady = result.0
        appendSection("沙盒能力", result.1)
        if !result.0 { lastError = "沙盒扩展不可用" }
    }

    /// 定位微信的 mmexpt 实验目录。
    ///
    /// 只有「容器身份已确认 + 遍历完整」时，没找到才能当成真的没有：
    /// 预算截断还照样输出「没有 mmexpt」会造成假阴性；容器认错时则会去遍历
    /// 本 App 自己的容器。两者都会让结论完全不可信。
    func locateDirectories() async {
        busy = true
        defer { busy = false }

        let snapshot: (dirs: [String], candidates: [String], text: String,
                       complete: Bool, verified: Bool) = await Task.detached {
            let report = WCExptScanRun(WCExptScanOptionsDefault())
            return (report.directories, report.candidateCacheDirectories,
                    report.text, report.complete, report.containerVerified)
        }.value

        exptDirectories = snapshot.dirs
        candidateDirectories = snapshot.candidates
        if let current = selectedDirectory, !snapshot.dirs.contains(current) {
            selectedDirectory = snapshot.dirs.first
        } else if selectedDirectory == nil {
            selectedDirectory = snapshot.dirs.first
        }
        appendSection("定位实验目录", snapshot.text)

        if snapshot.dirs.isEmpty {
            if !snapshot.complete {
                lastError = "扫描不完整，不能据此判定“没有 mmexpt”"
            } else if !snapshot.verified {
                lastError = "没能确认这是微信容器，结论不可信"
            } else if !snapshot.candidates.isEmpty {
                lastError = "确实没有 mmexpt：可以在下面选一个账号缓存目录，创建空的 mmexpt"
            } else {
                lastError = "微信容器里确实没有 mmexpt，也没有可用的账号缓存目录"
            }
        } else {
            lastError = nil
            if !snapshot.complete {
                append("⚠️ 遍历不完整：可能还有其它账号的 mmexpt 没被发现。")
            }
        }
    }

    /// 在选定的账号缓存目录下创建空的 mmexpt。
    ///
    /// 0 字节缓存文件在本工程里是明确的合法空容器（写入时会补 varint 容器头），
    /// 所以建完后「开关」页可以直接打开。已有非空文件时数据层会拒绝，不会覆盖。
    func prepareDirectory(_ parent: String) async {
        busy = true
        defer { busy = false }

        let dir = parent + "/mmexpt"
        let result: (Bool, String) = await Task.detached {
            let r = WCExptInsert.prepareEmptyDirectory(dir)
            return (r.ok, r.log)
        }.value

        appendSection("创建 mmexpt（\(parent)）", result.1)
        if result.0 {
            exptDirectories = [dir]
            selectedDirectory = dir
            candidateDirectories = []
            lastError = nil
            append("已创建空的实验缓存。去「开关」页打开即可（会写入并设为 1）。")
            await refreshSwitchState()
        } else {
            lastError = "创建 mmexpt 失败"
        }
    }

    // MARK: - 扫描与改写

    func scan() async {
        guard let dir = selectedDirectory else {
            lastError = "先在「诊断」页定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let key = target.key
        let result: ([HitInfo], String) = await Task.detached {
            var diag: NSString?
            let found = WCExptStore.scanKey(key, inDirectory: dir, diagnostic: &diag)
            return (found.map(HitInfo.init), diag as String? ?? "")
        }.value

        hits = result.0
        appendSection("扫描 \(key)", result.1)
        if result.0.isEmpty {
            append("没有命中。如果这个 key 确实没下发，可以直接用「开」插入，不需要先命中。")
        }
        lastError = result.0.isEmpty ? "未找到实验 key" : nil
    }

    func apply(value: String, to info: HitInfo) async {
        busy = true
        defer { busy = false }
        let result: (Bool, String) = await Task.detached {
            var diag: NSString?
            let success = WCExptStore.applyValue(value, to: info.makeHit(), diagnostic: &diag)
            return (success, diag as String? ?? "")
        }.value

        appendSection("改写 \(info.fileName) @\(info.keyOffset)", result.1)
        if result.0 {
            lastError = nil
            append("完成。请确认微信已完全退出，然后冷启动微信。")
            refreshBackups()
            await scan()
        } else {
            lastError = "改写失败"
        }
    }

    /// 向实验缓存插入一个新条目（key 不存在时用）。
    /// 需要微信完全退出，否则微信会把内存里的实验表写回磁盘覆盖修改。
    func insert(value: String) async {
        guard let dir = selectedDirectory else {
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let key = target.key
        let result: (Bool, String) = await Task.detached {
            let r = WCExptInsert.insertKey(key, value: value, inDirectory: dir)
            return (r.ok, r.log)
        }.value

        appendSection("插入 \(key) = \(value)", result.1)
        if result.0 {
            lastError = nil
            refreshBackups()
            await scan()
        } else {
            lastError = "插入失败"
        }
    }

    // MARK: - 开关（开 = 修改，关 = 还原）

    /// 第一次修改前记录下来的原始状态，用于「关」时精确还原。
    private struct ToggleRecord: Codable {
        var existed: Bool
        var exptId: String
        var itemBase64: String?
    }

    private func recordKey(_ key: String, _ dir: String) -> String {
        "weglass.toggle.\(dir).\(key)"
    }

    private func loadRecord(_ key: String, _ dir: String) -> ToggleRecord? {
        guard let data = UserDefaults.standard.data(forKey: recordKey(key, dir)) else { return nil }
        return try? JSONDecoder().decode(ToggleRecord.self, from: data)
    }

    private func saveRecord(_ record: ToggleRecord, _ key: String, _ dir: String) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: recordKey(key, dir))
    }

    private func clearRecord(_ key: String, _ dir: String) {
        UserDefaults.standard.removeObject(forKey: recordKey(key, dir))
    }

    /// 读取当前状态，刷新开关位置。
    func refreshSwitchState() async {
        guard let dir = selectedDirectory else {
            switchLoaded = false
            switchStatus = "先在「诊断」页定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let key = target.key
        let state = await Task.detached {
            WCExptInsert.state(forKey: key, inDirectory: dir)
        }.value

        appendSection("读取状态 \(key)", state.log)
        switchLoaded = true
        if !state.exists {
            switchOn = false
            switchStatus = "本地缓存里没有这个 key（当前为关）"
        } else if let value = state.value {
            let on = (Int(value) ?? 0) != 0
            switchOn = on
            switchStatus = "当前值 \(value)（\(on ? "已开启" : "已关闭")）"
        } else {
            switchOn = false
            switchStatus = "key 存在但没读到值，按关闭处理"
        }
    }

    /// 开 = 写入/覆盖为 1；关 = 还原到修改前的状态。
    func setSwitch(_ on: Bool) async {
        guard let dir = selectedDirectory else {
            switchOn = !on
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let key = target.key

        if on {
            // 只在第一次修改时记录原始状态，之后反复开关都还原到同一份原始状态。
            if loadRecord(key, dir) == nil {
                let state = await Task.detached {
                    WCExptInsert.state(forKey: key, inDirectory: dir)
                }.value
                let record = ToggleRecord(
                    existed: state.exists,
                    exptId: state.exptId ?? WCExptInsert.defaultExptId(),
                    itemBase64: state.itemBytes?.base64EncodedString()
                )
                saveRecord(record, key, dir)
                append("已记录修改前状态：\(state.exists ? "原本存在" : "原本不存在")")
            }

            let result: (Bool, String) = await Task.detached {
                let r = WCExptInsert.writeKey(key, value: "1", inDirectory: dir)
                return (r.ok, r.log)
            }.value
            appendSection("开启 \(key)", result.1)
            refreshBackups()
            if !result.0 {
                switchOn = false
                lastError = "开启失败"
                // 解析被拒时，自动附上字节级取证，省一次往返。
                append("写入被拒，自动执行字节级诊断：")
                await diagnose(maxDumpBytes: 2048)
                return
            }
            lastError = nil
            // 写入成功后自动验证：逐字段对比真实条目，按微信判定条件核对。
            await verify()
        } else {
            guard let record = loadRecord(key, dir) else {
                // 没有原始记录（记录被清掉或换了设备）：退而求其次，把值写成 0。
                let result: (Bool, String) = await Task.detached {
                    let r = WCExptInsert.writeKey(key, value: "0", inDirectory: dir)
                    return (r.ok, r.log)
                }.value
                appendSection("关闭 \(key)（没有原始记录，改为写 0）", result.1)
                refreshBackups()
                if !result.0 {
                    switchOn = true
                    lastError = "关闭失败"
                    return
                }
                lastError = nil
                await refreshSwitchState()
                return
            }

            let itemBytes = record.itemBase64.flatMap { Data(base64Encoded: $0) }
            let result: (Bool, String) = await Task.detached {
                let r = WCExptInsert.restoreKey(key,
                                                exptId: record.exptId,
                                                itemBytes: itemBytes,
                                                inDirectory: dir)
                return (r.ok, r.log)
            }.value
            appendSection("还原 \(key)", result.1)
            refreshBackups()
            if !result.0 {
                switchOn = true
                lastError = "还原失败"
                return
            }
            clearRecord(key, dir)
            lastError = nil
        }

        await refreshSwitchState()
    }

    /// 导出某个文件的完整结构，用于人工确认 schema。
    func dump(fileName: String) async {
        guard let dir = selectedDirectory else {
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let path = (dir as NSString).appendingPathComponent(fileName)
        let text: String = await Task.detached {
            var diag: NSString?
            let dumped = WCExptStore.dumpFile(path, maxNodes: 400, diagnostic: &diag)
            return dumped ?? "(读取失败：\(diag as String? ?? "未知"))"
        }.value
        appendSection("结构导出 \(fileName)", text)
    }

    // MARK: - 字节级诊断

    /// 对两个缓存做 hexdump + 逐偏移结构探测。只读，不写任何数据。
    /// - Parameter maxDumpBytes: 每个文件最多 dump 的字节数，0 = 不限。
    func diagnose(maxDumpBytes: UInt = 4096) async {
        guard let dir = selectedDirectory else {
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let text: String = await Task.detached {
            WCExptInsert.diagnoseDirectory(dir, maxDumpBytes: maxDumpBytes)
        }.value
        appendSection("字节级诊断", text)
        lastError = nil
    }

    /// 验证某个 key 的写入结果，并与真实条目逐字段对比。只读。
    func verify() async {
        guard let dir = selectedDirectory else {
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let key = target.key
        let text: String = await Task.detached {
            WCExptInsert.verifyKey(key, inDirectory: dir)
        }.value
        appendSection("写入验证 \(key)", text)
        lastError = nil
    }

    // MARK: - 备份

    func refreshBackups() {
        backups = WCExptStore.listBackups()
    }

    func restore(backup: String) async {
        guard let dir = selectedDirectory else {
            lastError = "先定位实验目录"
            return
        }
        busy = true
        defer { busy = false }
        let result: (Bool, String) = await Task.detached {
            var diag: NSString?
            let success = WCExptStore.restore(fromBackup: backup, toDirectory: dir, diagnostic: &diag)
            return (success, diag as String? ?? "")
        }.value
        appendSection("还原 \(backup)", result.1)
        lastError = result.0 ? nil : "还原未完全成功"
        if result.0 { await scan() }
    }
}
