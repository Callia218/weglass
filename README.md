# WeGlass

在**非 iPhone Duo 的直板机**上，用数据层方式打开微信 8.0.81 的液态玻璃（Liquid Glass）界面。

**不注入 dylib、不重签微信、不越狱** —— 只改微信自己留在本地的实验缓存文件。

> [!CAUTION]
> **本项目只在一台设备上验证过：iOS 27.2 + 微信 8.0.81。**
> 没有在其他机型、iPad、其他 iOS 版本、其他微信版本上做过任何测试。
> 它依赖一个 iOS 沙盒漏洞，且会改写微信的私有数据文件。
> **使用本项目造成的任何后果（设备异常、微信数据损坏、账号风险、失去保修等）由使用者自行承担。**
> 详见文末「风险与免责声明」。

---

## 它做什么

微信 8.0.81 的液态玻璃由一个 AB 实验开关控制：

```objc
+[WCUIConfig isLiquidGlassRedesignEnabled]
  = [DeviceInfo isiPhoneDuo]  ||  [[WCLiquidGlassRedesignState sharedState] enabled]
                                  ↑ 直板机走这一支
```

`enabled` 在**每次冷启动进入主界面**时由 `-[CAppViewControllerManager openMainFrameFirstStep:]`
调用 `+[WCUIConfig updateLiquidGlassRedesignForAccountLogin:]` 读取，值来自实验 key
`clicfg_ios26_redesign_enabled`：

```objc
[[WCExpt externalIMP] getExpt:@"clicfg_ios26_redesign_enabled" withBoolDef:NO]
  → [ExptService getStringExpt:] → [ExptService getAppExpt:] → MMExptItem.exptArgs
```

这个 key 在未灰度的账号上**根本不在本地缓存里**，所以只改写已有值没用 —— 必须能插入新条目。
本工具往下面两个文件各插一条，让微信读到自己「被下发」了这个实验：

```
<微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/
  exptappkey.cache    key -> exptId           ← 两个 map 都要写
  exptappitem.cache   exptId -> MMExptItem
```

### 关键实现：PBCoder 容器格式

微信自研的 PBCoder 序列化，底层是 protobuf 线格式，但**字典容器不是普通 protobuf message**：

```
[varint 容器长度头]                      ← 必须存在，解码时其值被忽略
  [varint klen][key][varint vsize][value]  ← 重复直到文件尾
```

`MMExptItem` 本身是标准 protobuf（13 个字段，field 6 = `exptArgs`）。
`startTimeSec = 0` / `endTimeSec = 0` 满足 `isReady` 且永不过期。

编码器是本工程自己写的：写入前必须能完整解析原文件（带头 / 无头两种形态都试，且恰好用完
所有字节），否则拒绝操作；变长改写还要通过往返校验。

### 为什么不需要处理 Duo 布局

竖排（右侧）标签栏需要两个条件同时成立：

```objc
if (![WCUIConfig supportVerticalBar])          return;  // = [DeviceInfo isiPhoneDuo]
if (![WCUIConfig isLiquidGlassRedesignEnabled]) return;
```

直板机上 `supportVerticalBar` 是 `NO`，第一行就返回底部横排模式 ——
正好是「iPhone Duo 内屏竖立」时的那套布局。所以打开实验开关后布局自动就是直板机形态。

---

## 运行环境

| 项 | 要求 | 说明 |
|---|---|---|
| **iOS** | **27.3 beta 1 及以下** | 沙盒漏洞在 27.3 beta 2 已被修补。**27.2 实测可用** |
| **微信** | **8.0.81** | key 名与判定链都是这个版本逆向出来的，其他版本未验证 |
| **设备** | 未越狱的直板 iPhone | 依赖侧载，不需要越狱 |
| **签名** | 必须保留 **App Groups** 能力 | AltStore / SideStore 自动处理；Sideloadly 需勾选保留 entitlements |
| **账号** | 微信已登录过至少一次 | 否则没有 `mmexpt` 目录 |

### 构建依赖

- **macOS** + **Xcode**（26.5 及以上即可构建 iOS 27 目标）
- **XcodeGen** —— `project.yml` 生成 `.xcodeproj`，工程文件不入库
- 无第三方 CocoaPods / SPM 依赖，全部代码在 `Sources/` 里

```bash
brew install xcodegen
cd weglass
# 编辑 project.yml，把 DEVELOPMENT_TEAM 改成你自己的 Team ID
xcodegen generate
open WeGlass.xcodeproj
```

命令行构建并打包（无签名，交给侧载工具重签）：

```bash
xcodebuild -project WeGlass.xcodeproj -scheme WeGlass \
  -sdk iphoneos -configuration Debug \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

---

## 使用步骤

1. **完全退出微信**（上滑清掉后台）。
   微信运行时会把内存里的实验表写回磁盘，覆盖你的修改 —— 这一步不能省。
2. 「诊断」页 →「检测沙盒能力」，确认返回 handle ≥ 0。
3. 「诊断」页 →「定位实验目录」，应该能看到 `mmexpt` 目录。
   这一步会完整遍历容器（最多 120 秒），日志末尾有「完整性」一行。
4. 「开关」页 → 打开开关。**开 = 写入并设为 1，关 = 还原到修改前的状态**。
5. **冷启动微信**。

### 开关行为

- **开**：key 不存在就插入；已存在就覆盖它的 item。反复开关不会堆积重复条目。
- **关**：还原到**第一次修改前**的状态。
  原本不存在 → 从两个 map 里删掉，文件逐字节回到修改前；
  原本存在 → 把 item 恢复成原始字节。
  原始状态在第一次开之前自动记录在 UserDefaults（`weglass.toggle.<dir>.<key>`）。
  记录丢失时降级为「把值写成 0」，日志会写明。
- **多账号要分别操作**：每个账号一份独立的 `mmexpt` 缓存，在「诊断」页下拉选择。

### 找不到 mmexpt 时

`mmexpt` 不是装上微信就有：微信要写过一次实验表才会创建它。
所以「完整扫描 + 容器身份确认」之后仍然没有，是**正常状态**，不是扫描坏了。

这时日志会列出微信的账号缓存目录（`Library/Caches/<32 位十六进制>`，按最近修改排序）。
在「诊断」页选一个，工具会：

- 新建 `<该目录>/mmexpt/`；
- 放两个 0 字节的 `exptappkey.cache` / `exptappitem.cache`
  （0 字节在数据层就是合法空容器，写入时会自动补上 varint 容器头）；
- 回读确认。

已有目录或非空文件一律不动，直接拒绝。建好后去「开关」页打开即可。

通常最近修改的目录就是当前账号；选错了不会损坏数据，但微信读不到，换一个再试。
**不确定时先把那个缓存目录复制一份出来。**

---

## 扫描与判定

「定位实验目录」不是简单地 `ls` 一遍，它分两阶段，并且会**明确告诉你能不能下结论**：

1. **已知布局探测**：直接检查 `Library/Caches`、`Library/Application Support`、
   `Library/Preferences`、`Documents`、`tmp` 及其一层子目录下的 `mmexpt`。
   复杂度是子目录数，不是整棵树。
2. **全树遍历**：显式栈迭代，预算 2000 万条目 / 50 万目录 / 120 秒 / 深度 128，
   根层按 `Library → Documents → tmp` 优先。

容器本身也要先验明正身：排除本 App 自己的容器 UUID，再读容器根的
`.com.apple.mobile_container_manager.metadata.plist`，比对
`MCMMetadataIdentifier == com.tencent.xin`；读不到时才退回结构校验
（`com.tencent.xin.plist` + `Documents/MMappedKV` 同时存在）。

日志里会有一行「完整性」。**只有 `✅ 完整` 且身份已确认，没找到才是真的没有：**

| 日志 | 含义 | 该做什么 |
|---|---|---|
| `✅ 完整` + `com.tencent.xin` + 有命中 | 正常 | 继续开关 |
| `✅ 完整` + `com.tencent.xin` + 无命中 | 这份缓存确实不存在 | 在「诊断」页选账号缓存目录创建空 `mmexpt`，再开关 |
| `❌ 不完整` | 结果被预算/超时/深度/权限截断 | 不许下“没有”的结论，看日志里停在哪 |
| `⚠️ 不是微信` / `读不到` | 容器没认对 | 先解决定位，别写入 |

细节见 [docs/scan.md](docs/scan.md)。

### 在备份里找 mmexpt

「备份」页 →「打开查找」，选一个已解压的备份文件夹，只读扫描：

- 不会因为 `startAccessingSecurityScopedResource()` 返回 false 就放弃；
- 统计目录数、条目数、符号链接、读取错误，找不到时区分「完整扫描过」和「有读取失败」；
- 除按名字找 `mmexpt`，还按 `expt*.cache` / `expt*.lst` 文件名反查被改名的目录。

---

## 安全设计

- **结构校验闸门**：写入前必须能完整解析原文件（带头 / 无头两种形态都试，且恰好用完所有字节），
  否则拒绝操作，不会写坏文件。
- **自动备份**：每次改写前把原文件存到 `Documents/Backups/<时间戳>/`，最多保留 10 份。
  可用「文件」App 或 Finder / iTunes 导出到电脑。
- **写后回读校验**：写入后重新读取比对，不一致则自动从备份还原。
- **诊断全只读**：hexdump、验证、扫描都不写任何数据。

---

## 已知限制

- **服务端同步可能覆盖**。`checkToGetSvrAppExpt` 每次 `getAppExpt:` 都会触发向服务器拉列表；
  `asyncOnGotAppExptList:` 里的 `safeRemoveObjectForKey:` 只删服务器明确下发的 `deleteExptIds`，
  常规同步不会抹掉插入的条目 —— 但**只要微信在运行，内存表写回就可能覆盖磁盘**。
  失效时重新走一遍开关即可。
- **退出登录会强制关闭**。`-[MicroMessengerAppDelegate closeMainFrameWithoutReset]` 会以
  `arg = 0` 调用同一方法，无条件把 `enabled` 置 `NO` 并重置 `initialized`。
  必须在**已登录状态**下冷启动才生效。
- **搜索页 Duo 新样式开不了**。`clicfg_ios_websearch_duo_new_style` 的默认值本来就是 1，
  但 `+[FTSWebSearchMgr isDuoNewStyleEnabled]` 第一关就是
  `if (![WCUIConfig supportPhoneLandscapeUI]) return NO`，而那是纯 `[DeviceInfo isiPhoneDuo]`，
  **没有任何实验 key 能绕过**。搜索栏玻璃布局依赖同一条件，同样开不了。
- **`isLargeNavigationItem` 改不了**。它是派生值
  `isiPhoneDuo || (isiOS26plus && !isLiquidGlassRedesignEnabled)`，没有 setter，
  液态玻璃打开后自动变 `NO`。
- **微信版本升级后大概率失效**。key 名、判定链、目录结构、PBCoder 容器格式都是 8.0.81 的实现。
  升级后先跑「扫描」和「字节级诊断」确认结构还认不认。建议关闭微信自动更新。
- **液态玻璃是全局 UI 改动**（1674 处引用）。官方既然对非 Duo 机型做了实验开关，
  说明它还在灰度，UI 上有瑕疵是正常的 —— 不是你的改动坏了。

---

## 风险与免责声明

**请在完全理解以下内容后再决定是否使用。**

1. **依赖 iOS 沙盒漏洞。** `worse_query` 利用的是 iOS 26 / 27 上 `container_query` 相关的
   沙盒逃逸问题，用于为微信数据容器申请 sandbox extension token。
   这是**绕过系统安全机制**的行为，Apple 已在 iOS 27.3 beta 2 修补。
   使用它可能违反设备使用条款，**可能导致设备被 Apple 限制、失去保修或出现其他不可预期后果**。
2. **会改写微信的私有数据文件。** 虽然本工具做了结构校验、自动备份和回读校验，
   但**任何写入第三方 App 私有数据的操作都有风险**。微信可能因此异常、丢失数据，
   也可能触发账号风控。**操作前请务必确认微信数据已备份。**
3. **只在单一设备上测试过。** 机型、iOS 版本、微信版本、账号灰度状态
   任何一项不同都可能导致结果不同或完全无效。**没有、也无法在其他设备上验证。**
4. **没有代码签名保证。** 本工程默认用 ad-hoc 签名打包，需要你自己用侧载工具重签。
   侧载工具会用自己的证书重签，App Group 会被自动改名 —— 工具内部已做适配，
   但**自签名的 App 不受 Apple 的安全审查**。
5. **可能随时失效。** 微信服务端同步、版本更新、iOS 更新都可能让改动失效。
   失效后需要重新操作。
6. **开源许可传染。** `worse_query` 是 GPL-3.0，本工程原样引用，
   因此**本工程整体按 GPL-3.0 授权**。如果你要闭源分发或二次开发，请注意 GPL 的约束。

> **作者不对本软件的适用性、可靠性、正确性作任何明示或暗示的保证。
> 使用者自行判断并承担全部风险。作者不对任何直接、间接、偶然、特殊或后果性损害负责，
> 包括但不限于设备损坏、数据丢失、账号封禁。**
>
> **如果你不接受这些风险，请不要使用本项目。**

本项目仅用于**技术研究与学习**，请勿用于任何非法用途。

---

## 项目结构

```
weglass/
├── project.yml                  XcodeGen 配置（单一 target）
├── WeGlass.entitlements         App Group 能力
├── Sources/
│   ├── worse_query.{h,m}        沙盒扩展（GPL-3.0，原样引用）
│   ├── WCSandbox.{h,m}          容器定位 / inode 反查 / 两阶段遍历
│   ├── PBWire.{h,m}             protobuf 线格式解析与重编码
│   ├── ExptStore.{h,m}          扫描、改写、备份、还原、校验
│   ├── ExptInsert.{h,m}         插入 / 幂等写入 / 还原 / hexdump 诊断 / 写入验证
│   ├── BackupScanView.swift     在备份文件夹里找 mmexpt（只读）
│   ├── AppModel.swift           状态与业务逻辑
│   ├── ContentView.swift        UI（诊断 / 开关 / 备份）
│   ├── App.swift
│   └── Bridge.h                 ObjC 桥接头
└── docs/
    └── scan.md                  扫描与完整性判定
```

## 致谢与许可

- [forcequitOS/worse_query](https://github.com/forcequitOS/worse_query) —— iOS 沙盒扩展，
  **GPL-3.0**，`Sources/worse_query.{h,m}` 原样引用、未做修改，版权归 Taj C (forcequit) 所有。
- 其余代码为本工程新写，整体按 **GPL-3.0** 授权，见 [LICENSE](LICENSE)。
