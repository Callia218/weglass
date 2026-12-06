import SwiftUI
import Combine
import UniformTypeIdentifiers

/// 「备份」页里的只读查找：在一个已解压的备份文件夹里搜 mmexpt。
///
/// 做成普通 View 而不是独立 App：同一个 target 里只能有一个 `@main`
/// （在 App.swift），独立入口会编不过。这里由 BackupView 用 NavigationLink 推入，
/// 只读、不需要 App Group、不改任何文件。
struct BackupScanView: View {
    @StateObject private var progress = BackupScanProgress()
    @State private var picking = false
    @State private var busy = false
    @State private var job: Task<Void, Never>?
    @State private var report = "选一个已解压、保留原始目录名的备份文件夹。只读取目录项，不修改备份。"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button("选择备份文件夹") { picking = true }.disabled(busy)
                if busy {
                    Button("停止", role: .destructive) { job?.cancel() }
                }
            }

            if busy {
                ProgressView(progress.entries == 0
                             ? "正在扫描…"
                             : "已扫描 \(progress.directories) 个目录、\(progress.entries) 个条目…")
            }

            ScrollView {
                Text(report)
                    .textSelection(.enabled)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .navigationTitle("查找 mmexpt")
        .onDisappear { job?.cancel() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .failure(let error):
                report = "选择文件夹失败：\(error.localizedDescription)"
            case .success(let root):
                start(root)
            }
        }
    }

    private func start(_ root: URL) {
        busy = true
        report = ""
        progress.reset()
        // 用 detached 而不是外层 Task：停止按钮要能取消到真正在跑的那个任务。
        job = Task.detached(priority: .userInitiated) {
            let text = searchBackup(root, progress: progress)
            await MainActor.run {
                report = text
                busy = false
            }
        }
    }
}

/// 扫描进度。后台线程写、主线程读，所以所有写入都回到主队列。
final class BackupScanProgress: ObservableObject {
    @Published var directories = 0
    @Published var entries = 0

    func update(directories: Int, entries: Int) {
        DispatchQueue.main.async {
            self.directories = directories
            self.entries = entries
        }
    }

    func reset() { update(directories: 0, entries: 0) }
}

// MARK: - 扫描

private func isCancelled() -> Bool {
    withUnsafeCurrentTask { $0?.isCancelled ?? false }
}

private func relativePath(_ url: URL, _ root: URL) -> String {
    let base = root.standardizedFileURL.path
    let full = url.standardizedFileURL.path
    if full == base { return "." }
    if full.hasPrefix(base + "/") { return String(full.dropFirst(base.count + 1)) }
    return full
}

/// 只读、穷尽式扫描所选目录，找 mmexpt 以及任何放着 expt*.cache 的目录。
///
/// 旧实现有两个致命问题：
///  1. `startAccessingSecurityScopedResource()` 返回 false 就直接放弃。
///     这个值只表示「URL 是不是安全作用域」，不代表没有权限；
///     选到 App 自己 Documents 里的目录时它经常是 false，于是永远“扫描不完整”。
///  2. 没有覆盖统计：找不到时无法区分「真的没有」和「根本没读到」。
private func searchBackup(_ root: URL, progress: BackupScanProgress) -> String {
    let files = FileManager.default

    let scopeGranted = root.startAccessingSecurityScopedResource()
    defer { if scopeGranted { _ = root.stopAccessingSecurityScopedResource() } }

    var isDirectory: ObjCBool = false
    guard files.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        return "所选路径不是文件夹：\(root.path)"
    }
    if root.lastPathComponent.caseInsensitiveCompare("mmexpt") == .orderedSame {
        return "所选文件夹本身就是 mmexpt：\n\(root.path)"
    }
    do {
        _ = try files.contentsOfDirectory(atPath: root.path)
    } catch {
        return "无法读取所选文件夹：\(error.localizedDescription)\n\n"
            + "如果是压缩包，请先解压成文件夹再选；如果是从「文件」App 选的，"
            + "确认这个目录仍然可访问。"
    }

    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
    var matches: [String] = []
    var exptCacheDirs: [String] = []
    var directories = 0
    var entries = 0
    var symlinks = 0
    var errors = 0
    var errorSamples: [String] = []
    var cancelled = false

    guard let enumerator = files.enumerator(at: root,
                                            includingPropertiesForKeys: Array(keys),
                                            options: [],   // 不跳过隐藏文件、不跳过 package
                                            errorHandler: { url, error in
        errors += 1
        if errorSamples.count < 10 {
            errorSamples.append("\(url.path)：\(error.localizedDescription)")
        }
        return true
    }) else {
        return "无法枚举所选文件夹（FileManager.enumerator 返回 nil）。"
    }

    for case let item as URL in enumerator {
        if isCancelled() { cancelled = true; break }

        entries += 1
        if entries % 4096 == 0 { progress.update(directories: directories, entries: entries) }

        let values: URLResourceValues
        do {
            values = try item.resourceValues(forKeys: keys)
        } catch {
            errors += 1
            if errorSamples.count < 10 {
                errorSamples.append("\(item.path)：\(error.localizedDescription)")
            }
            continue
        }

        if values.isSymbolicLink == true {
            symlinks += 1
            enumerator.skipDescendants()
            continue
        }

        let name = item.lastPathComponent
        if values.isDirectory == true {
            directories += 1
            if name.caseInsensitiveCompare("mmexpt") == .orderedSame {
                let relative = relativePath(item, root)
                if !matches.contains(relative) { matches.append(relative) }
                continue    // mmexpt 内部不会再套一个 mmexpt
            }
        } else if values.isRegularFile == true {
            // 目录被改名也能认出来：靠 exptappkey.cache / exptappitem.cache 这些文件名。
            let lower = name.lowercased()
            if lower.hasPrefix("expt") && (lower.hasSuffix(".cache") || lower.hasSuffix(".lst")) {
                let relative = relativePath(item.deletingLastPathComponent(), root)
                if !exptCacheDirs.contains(relative), exptCacheDirs.count < 200 {
                    exptCacheDirs.append(relative)
                }
            }
        }
    }

    progress.update(directories: directories, entries: entries)

    var lines: [String] = []
    lines.append("扫描范围：\(root.path)")
    lines.append("安全作用域：\(scopeGranted ? "已获得" : "未使用（按直接路径访问）")")
    lines.append("目录 \(directories) 个，条目 \(entries) 个，符号链接 \(symlinks) 个（未跟随），读取错误 \(errors) 次")
    lines.append("")

    if matches.isEmpty && exptCacheDirs.isEmpty {
        if cancelled {
            lines.append("已取消：结果不完整，不能据此判断有没有 mmexpt。")
        } else if errors > 0 {
            lines.append("没有找到 mmexpt，但有 \(errors) 次读取失败 —— 结果不完整，不能据此判定没有。")
            lines.append("失败样例：")
            lines.append(contentsOf: errorSamples.map { "  " + $0 })
        } else {
            lines.append("已完整扫描：没有名为 mmexpt 的目录，也没有 expt*.cache 文件。")
            lines.append("如果你确定微信已登录过，说明这份备份里没有实验缓存（可能导出时就没包含 Library/Caches）。")
        }
        return lines.joined(separator: "\n")
    }

    if !matches.isEmpty {
        lines.append("找到 \(matches.count) 个 mmexpt：")
        lines.append(contentsOf: matches.sorted().map { "  " + $0 })
        lines.append("")
    }

    if !exptCacheDirs.isEmpty {
        lines.append("另有 \(exptCacheDirs.count) 个目录里有 expt*.cache（目录名可能被改过）：")
        lines.append(contentsOf: exptCacheDirs.sorted().prefix(200).map { "  " + $0 })
        lines.append("")
    }

    if cancelled {
        lines.append("⚠️ 已取消，列表可能不全。")
    } else if errors > 0 {
        lines.append("⚠️ 有 \(errors) 次读取失败，列表可能不全：")
        lines.append(contentsOf: errorSamples.map { "  " + $0 })
    } else {
        lines.append("扫描完整：以上是全部命中。")
    }

    return lines.joined(separator: "\n")
}
