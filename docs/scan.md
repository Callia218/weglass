# 扫描与完整性判定

这篇说明「定位实验目录」到底做了什么，以及为什么它的结论可以信。

## 目标路径

微信 8.0.81 把实验缓存放在：

```
<微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/
    exptappkey.cache     key -> exptId
    exptappitem.cache    exptId -> MMExptItem
```

容器根形如 `/private/var/mobile/Containers/Data/Application/<UUID>`。
`mmexpt` 本身只有 4 层深，但容器里 `Documents/` 动辄几十万条目，所以「能不能找到」
取决于先走哪条分支、以及预算够不够，而不是深度。

## 容器身份

微信容器的路径拿不到（`LSApplicationProxy.dataContainerURL` 常为 nil，
`container_query` 对别的 App 的容器会被 containermanagerd 拒绝），所以先按
inode 反查：`fsgetpath` 从当前 inode 高水位向下扫，命中 `Containers/Data/Application/`
且路径里出现 `com.tencent.xin` 的项。

但**「路径里出现 com.tencent.xin」不等于「这是微信的容器」**：本 App 自己就会缓存
`TimeVault/AppIcons/com.tencent.xin.png` 这类文件。所以每个候选还要过两道关：

1. **排除自己**：容器 UUID 与本 App `NSHomeDirectory()` 的 UUID 相同就跳过。
2. **验明正身**：读容器根的 `.com.apple.mobile_container_manager.metadata.plist`，
   要求 `MCMMetadataIdentifier == com.tencent.xin`。

元数据读不到时退回结构校验：`Library/Preferences/com.tencent.xin.plist` 与
`Documents/MMappedKV` 同时存在，才按微信容器处理。两条都不成立时，
结论里会写明「身份未确认」。

## 两阶段

**第一阶段：已知布局探测。** 对 `Library/Caches`、`Library/Application Support`、
`Library/Preferences`、`Documents`、`tmp` 五个已知父目录，先看自己下面有没有 `mmexpt`，
再逐个看子目录下面有没有。复杂度是子目录数，正常几百到几千次 `lstat`，毫秒级。

**第二阶段：全树遍历。** 显式栈迭代（不用递归），根层按
`Library → Documents → tmp → 其它` 的顺序入栈，避免预算先被 `Documents` 里的媒体吃掉。
每进入一个目录都 `opendir/readdir`，用 `d_type` 判断类型，`DT_UNKNOWN` 才退回 `lstat`。

默认预算：

| 参数 | 默认值 |
|---|---|
| 条目上限 | 20,000,000 |
| 目录上限 | 500,000 |
| 超时 | 120 秒 |
| 深度上限 | 128 层 |

## 完整性

扫描结束后会给出一个明确的 `complete` 判定。以下任何一条成立即为**不完整**：

- 只做了第一阶段（未做全树遍历）
- 超时（记录停在哪个目录）
- 条目/目录预算用尽（记录停在哪个目录）
- 有目录超过深度上限
- 有目录 `opendir` 失败（权限或竞态）
- 还有目录没展开

不完整时，日志会列出「未完成下钻的目录」样例，并且**不会**输出
「确实没有 mmexpt」这种结论。

## 日志读法

```
── 容器 ──
容器：/private/var/mobile/Containers/Data/Application/44B4050B-…
系统元数据标识：com.tencent.xin（✅ 与 com.tencent.xin 一致）

── 第一阶段：已知布局探测 ──
  ★ …/Library/Caches/<md5>/mmexpt
  探测 5 个已知父目录、N 个子目录，命中 1 个 mmexpt

── 第二阶段：全树遍历 ──
访问条目 …，进入目录 …，opendir 失败 0，深度超限 0，跳过符号链接 0
用时 …s

── 完整性 ──
✅ 完整：没有触发预算、超时、深度或权限中止。
```

判定表：

| 组合 | 含义 |
|---|---|
| `✅ 完整` + 身份已确认 + 有命中 | 正常 |
| `✅ 完整` + 身份已确认 + 无命中 | 缓存确实不存在，先创建空 `mmexpt`（见下节） |
| `❌ 不完整` | 不能下“没有”的结论 |
| `⚠️ 身份未确认` | 定位错了，先别写 |

## mmexpt 内部扫描

「开关」页的「扫描」只读地列出目标 key 出现在哪些缓存文件里：

- 递归 `mmexpt` 下的子目录（深度 2），隐藏文件不跳过；
- 每个文件单独报告读取失败原因（errno）；
- 单个文件超过 64 MB 直接跳过并说明；
- 末尾给出「共扫描 N 个文件，命中 M 个」。

## 备份扫描

「备份」页 →「打开查找」用于在**导出的备份**里找 `mmexpt`：

- `startAccessingSecurityScopedResource()` 返回 false 只表示 URL 不是安全作用域，
  不代表没权限，因此不会因此放弃；
- 统计目录、条目、符号链接、读取错误；有读取失败时不会说「完整扫描过」；
- 除了按目录名找 `mmexpt`，还会按 `exptappkey.cache` / `exptappitem.cache`
  这些文件名反查被改名的目录。

## 找不到 mmexpt 时

`mmexpt` 不是安装时就有：微信要写过一次实验表才会创建它。所以「完整扫描 + 身份确认」
之后仍然没有，是正常状态，不是扫描的问题。

这时日志会给出一组候选：

```
── 没有 mmexpt：可选的账号缓存目录（按最近修改排序）──
  12-05 22:41  1823 项  …/Library/Caches/67bf67cfdbf0f7ad1252479819f4010c
```

微信为每个登录过的账号建 `Library/Caches/<32 位十六进制>/`，当前账号通常是最新修改的。
在「诊断」页选一个，工具会：

1. 新建 `<该目录>/mmexpt/`；
2. 放两个 0 字节的 `exptappkey.cache` / `exptappitem.cache`；
3. 回读确认。

为什么 0 字节可以：解码器是「先读一个 varint 容器头，再读若干 key/value 对」，
0 字节对应空字典；正常写入路径会补上头部并追加条目（`EncodeContainer(..., hasHeader: YES)`）。
数据层把 `len == 0` 显式当作合法空容器，不是伪造数据。

安全边界：

- 目录名必须叫 `mmexpt`，否则拒绝；
- 任何一个缓存文件已存在且非 0 字节 → 整体拒绝，不覆盖；
- 拿不到沙盒令牌就失败退出，不会在别的路径乱写；
- 选错账号目录不会损坏数据，只是微信读不到。

## 常见误判

- **把本 App 的容器当微信容器**：见「容器身份」一节，靠 UUID 排除 + 元数据校验。
- **「没找到」其实是没扫到**：看「完整性」那一段，不完整就重跑或看停在哪。
- **「没有 mmexpt」就以为没救了**：可以创建空缓存继续，见上一节。
