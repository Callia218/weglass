import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            DiagnosticView(model: model)
                .tabItem { Label("诊断", systemImage: "stethoscope") }

            ToggleView(model: model)
                .tabItem { Label("开关", systemImage: "switch.2") }

            BackupView(model: model)
                .tabItem { Label("备份", systemImage: "externaldrive") }
        }
    }
}

// MARK: - 共用组件

private struct SectionCard<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct LogPanel: View {
    let text: String
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("日志", systemImage: "text.alignleft")
                    .font(.headline)
                Spacer()
                if !text.isEmpty {
                    ShareLink(item: text) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("导出日志")
                    Button("清空", action: onClear)
                        .font(.footnote)
                        .accessibilityLabel("清空日志")
                }
            }
            ScrollView {
                Text(text.isEmpty ? "还没有输出。" : text)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(minHeight: 160)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct WarningBanner: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .combine)
    }
}

private struct BusyRow: View {
    let busy: Bool

    var body: some View {
        if busy {
            HStack(spacing: 8) {
                ProgressView()
                Text("处理中…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("处理中")
        }
    }
}

// MARK: - 诊断

private struct DiagnosticView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SectionCard(title: "设备", systemImage: "iphone") {
                        Text(model.systemDescription)
                            .font(.body)
                        if let error = model.lastError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    SectionCard(title: "沙盒能力", systemImage: "lock.open") {
                        Text("本工具依赖 worse_query 沙盒扩展，只在 iOS 27.3 beta 1 及以下可用。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await model.probeSandbox() }
                        } label: {
                            Label("检测沙盒能力", systemImage: "bolt.horizontal.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy)
                        .accessibilityLabel("检测沙盒能力")

                        if model.sandboxReady {
                            Label("沙盒扩展可用", systemImage: "checkmark.seal.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        }
                    }

                    SectionCard(title: "微信实验目录", systemImage: "folder") {
                        Text("目标路径：<微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await model.locateDirectories() }
                        } label: {
                            Label("定位实验目录", systemImage: "magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy)
                        .accessibilityLabel("定位微信实验目录")

                        if model.exptDirectories.isEmpty {
                            Text("尚未定位。微信需要至少登录过一次。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)

                            if !model.candidateDirectories.isEmpty {
                                Divider()
                                Text("没有 mmexpt：微信还没把实验表落盘。可以在一个账号缓存目录下创建空的 mmexpt —— "
                                     + "只新建目录和两个 0 字节缓存文件，已有非空文件不会被覆盖。")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                                ForEach(model.candidateDirectories.prefix(3), id: \.self) { parent in
                                    Button {
                                        Task { await model.prepareDirectory(parent) }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(parent.split(separator: "/").suffix(2).joined(separator: "/"))
                                                .font(.system(.footnote, design: .monospaced))
                                            Text(parent)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(model.busy)
                                    .accessibilityLabel("在 \(parent) 下创建 mmexpt")
                                }
                                Text("通常最近修改的那个就是当前账号；选错了不会损坏数据，但微信读不到，换一个再试。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Picker("账号目录", selection: $model.selectedDirectory) {
                                ForEach(model.exptDirectories, id: \.self) { dir in
                                    Text(dir.split(separator: "/").suffix(2).joined(separator: "/"))
                                        .tag(Optional(dir))
                                }
                            }
                            .pickerStyle(.menu)
                            .accessibilityLabel("选择要操作的账号目录")
                        }
                    }

                    BusyRow(busy: model.busy)

                    SectionCard(title: "输出", systemImage: "doc.text") {
                        LogPanel(text: model.log) { model.clearLog() }
                    }
                }
                .padding(16)
            }
            .navigationTitle("诊断")
        }
    }
}

// MARK: - 开关

private struct ToggleView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    WarningBanner(message: "改写前必须把微信完全退出（上滑清掉后台）。"
                                          + "微信运行时会把内存里的实验表写回磁盘，覆盖你的修改。")

                    SectionCard(title: "实验开关", systemImage: "switch.2") {
                        Picker("目标实验", selection: $model.target) {
                            ForEach(ExptTarget.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityLabel("选择要改写的实验")

                        Text(model.target.key)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                        Text(model.target.note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Divider()

                        Toggle(isOn: Binding(
                            get: { model.switchOn },
                            set: { newValue in
                                model.switchOn = newValue
                                Task { await model.setSwitch(newValue) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.switchOn ? "已开启" : "已关闭")
                                    .font(.body)
                                Text(model.switchStatus)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(model.busy || model.selectedDirectory == nil)
                        .accessibilityLabel(model.target.title)

                        Text("开：把这个实验写入缓存并设为 1（已存在则覆盖）。"
                             + "关：还原到第一次修改前的状态——原本不存在的条目会被删除，"
                             + "原本存在的会恢复原值。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Button {
                            Task { await model.refreshSwitchState() }
                        } label: {
                            Label("读取当前状态", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy || model.selectedDirectory == nil)
                        .accessibilityLabel("读取当前状态")
                    }

                    SectionCard(title: "结构查看（只读）", systemImage: "list.bullet") {
                        Text("只用于确认缓存结构，不会写入任何数据。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Button {
                            Task { await model.scan() }
                        } label: {
                            Label("扫描", systemImage: "magnifyingglass.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy || model.selectedDirectory == nil)
                        .accessibilityLabel("扫描实验缓存")

                        Button {
                            Task { await model.diagnose(maxDumpBytes: 2048) }
                        } label: {
                            Label("字节级诊断（hexdump）", systemImage: "doc.text.magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy || model.selectedDirectory == nil)
                        .accessibilityLabel("对两个缓存做 hexdump 与结构探测")

                        Text("写入被拒时用它取证：输出完整 hexdump、开头 varint 解读、"
                             + "逐偏移试解析结果。不会修改任何文件。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if model.hits.isEmpty {
                            Text("还没有扫描结果。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(model.hits) { hit in
                                HitCard(model: model, hit: hit)
                            }
                        }
                    }

                    BusyRow(busy: model.busy)

                    SectionCard(title: "输出", systemImage: "doc.text") {
                        LogPanel(text: model.log) { model.clearLog() }
                    }
                }
                .padding(16)
            }
            .navigationTitle("开关")
            .task { await model.refreshSwitchState() }
            .onChange(of: model.target) { _, _ in
                Task { await model.refreshSwitchState() }
            }
            .onChange(of: model.selectedDirectory) { _, _ in
                Task { await model.refreshSwitchState() }
            }
        }
    }
}

private struct HitCard: View {
    @ObservedObject var model: AppModel
    let hit: HitInfo
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(hit.fileName, systemImage: "doc.badge.gearshape")
                .font(.subheadline)
            LabeledContent("偏移") { Text("\(hit.keyOffset)") }
                .font(.footnote)
            LabeledContent("当前值") {
                Text(hit.currentValue ?? "(未识别)")
                    .font(.system(.footnote, design: .monospaced))
            }
            .font(.footnote)
            LabeledContent("候选值字段") { Text("\(hit.candidateCount)") }
                .font(.footnote)

            Button {
                expanded.toggle()
            } label: {
                Label(expanded ? "收起结构" : "查看结构", systemImage: expanded ? "chevron.up" : "chevron.down")
                    .font(.footnote)
            }
            .accessibilityLabel(expanded ? "收起结构详情" : "查看结构详情")

            if expanded {
                ScrollView(.horizontal) {
                    Text(hit.context ?? "(无上下文)")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                }
                .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

                Button {
                    Task { await model.dump(fileName: hit.fileName) }
                } label: {
                    Label("导出整个文件结构到日志", systemImage: "arrow.down.doc")
                        .font(.footnote)
                }
                .accessibilityLabel("导出整个文件的结构")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 备份

private struct BackupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SectionCard(title: "备份位置", systemImage: "folder.badge.gearshape") {
                        Text(WCExptStore.backupRoot())
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Text("每次改写前自动备份原文件，最多保留 10 份。"
                             + "可以用「文件」App 或 Finder/iTunes 把 Documents/Backups 导出到电脑。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    SectionCard(title: "已有备份", systemImage: "clock.arrow.circlepath") {
                        if model.backups.isEmpty {
                            Text("还没有备份。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(model.backups, id: \.self) { name in
                                HStack {
                                    Text(name)
                                        .font(.system(.footnote, design: .monospaced))
                                    Spacer()
                                    Button("还原") {
                                        Task { await model.restore(backup: name) }
                                    }
                                    .font(.footnote)
                                    .disabled(model.busy || model.selectedDirectory == nil)
                                    .accessibilityLabel("从备份 \(name) 还原")
                                }
                                if name != model.backups.last {
                                    Divider()
                                }
                            }
                        }
                        Button {
                            model.refreshBackups()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                                .font(.footnote)
                        }
                        .accessibilityLabel("刷新备份列表")
                    }

                    SectionCard(title: "在导出的备份里找 mmexpt", systemImage: "magnifyingglass") {
                        Text("选一个已解压的备份文件夹，搜索 mmexpt 和 expt*.cache。只读，不修改备份。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        NavigationLink {
                            BackupScanView()
                        } label: {
                            Label("打开查找", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("在备份文件夹里查找 mmexpt")
                    }

                    BusyRow(busy: model.busy)

                    SectionCard(title: "输出", systemImage: "doc.text") {
                        LogPanel(text: model.log) { model.clearLog() }
                    }
                }
                .padding(16)
            }
            .navigationTitle("备份")
        }
    }
}
