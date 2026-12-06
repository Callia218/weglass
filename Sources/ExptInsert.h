//
//  ExptInsert.h
//  向微信 mmexpt 实验缓存**插入**一个新实验条目。
//
//  背景：clicfg_ios26_redesign_enabled 这类 key 在账号未灰度时根本不在本地缓存里，
//  只改写已有值无济于事，必须能插入。社区里没有现成的 PBCoder 插入实现，
//  格式全部由微信 8.0.81 反汇编确认：
//
//  ── 字典容器（exptappkey.cache / exptappitem.cache）──
//    整文件读取：-[ExptService tryToLoadAppExpt] @0x101546b4c
//      → +[PBCoder decodeContainerOfClass:withValueClass:fromFile:] @0x116506890
//      → decodeContainerOfClass:withValueClass:fromData: @0x116506934
//      → -[PBCoder decodeOneDictionaryOfValueClass:orValueCType:ignoreSize:1 greedy:0 hasError:nil]
//        @0x116503ed8（block 主体 @0x116504134）：
//          size = readRawVarint32()                    ← 容器长度头
//          ignoreSize=1 → limit = 数据总长 - 该 varint 自身长度（头的值被忽略）
//          pushLimit(limit)
//          循环直到 limit：key = readString()（[varint len][utf8]）
//                        value = decodeOneObject:ofClass: / decodeOneValueOfCType:
//    值定界（-[PBCoder decodeOneObject:ofClass:] @0x116505adc）：
//      PB 对象（MMExptItem）→ readRawVarint32 + pushLimit，即 [varint size][protobuf 字节]
//      NSString           → readString()，即 [varint len][utf8]
//    写入侧（+[PBCoder appendOneDictionaryValue:forKey:toFile:] @0x1165072dc）：
//      文件为空 → +[PBCoder encodeObject:toFile:] 写一个单元素数组根对象（带长度头）
//      文件非空 → 对 key、value 各调 appendOneArrayValue:toFile:（裸元素追加，不改头）
//    → 所以整个文件 = [varint 容器长度头] + 若干 [varint klen][key][varint vsize][value]
//      头必须存在（解码器会先读一个 varint），其值解码时被忽略；
//      重建时按 appendArray:toFile: @0x1165073d8 的校验（len == varintSize + varintValue）
//      写成「头 = 头之后的内容长度」。
//    数组根对象同理（decodeOneArray block @0x1165039dc）：一个长度头 + 裸元素，**没有元素计数**。
//
//  ── 嵌套字典属性（MMExptItem.exptArgs，field 6）──
//    -[PBCoder decodeOneProperty:ofObject:] @0x116504ac4 的字典分支 @0x116505374
//      → decodeOneDictionary…ignoreSize:0 greedy:0：读一个 varint 当 size 再 pushLimit
//    而这个 varint 正是外层 protobuf 字段自带的长度前缀，
//    → 所以 field 6 = [tag 0x32][varint 内容长度][裸 key/value 对]，不需要额外内层头。
//
//  ── MMExptItem 字段（+[MMExptItem initialize] @0x102b17f88 注册）──
//    1 exptId(uint32) 2 groupId(uint32) 3 exptSeq(uint32) 4 startTimeSec(uint32)
//    5 endTimeSec(uint32) 6 exptArgs(NSDictionary<NSString,NSString>) 7 exptType(uint32)
//    8 subType(uint32) 9 exptCheckSum(NSString) 10 fromSystem(uint32)
//    11 bucketSrc(uint64) 12 paramHashVal(NSString) 13 useFlag(uint32)
//    对象本身是标准 protobuf：每个字段带 field number 与 wire type。
//
//  ── 有效性（-[MMExptItem isReady] @0x102b18064）──
//    startTimeSec <= now 且 (endTimeSec == 0 或 endTimeSec >= now)
//    → startTimeSec 填 0、endTimeSec 填 0 即永不过期。
//
//  ── 取值（-[ExptService getStringExpt:andNeedReport:] @0x101541e98）──
//    getAppExpt:key → exptId = [exptAppKeyMap objectForKey:key]（必须 length > 0）
//                 → item   = [exptAppItemMap objectForKey:exptId]
//    值 = [[item exptArgs] objectForKey:key]
//    → exptArgs 必须是 {key: "1"}，且两个 map 都要写入。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一次插入操作的结果与诊断。
@interface WCExptInsertResult : NSObject
@property (nonatomic) BOOL ok;
@property (nonatomic, strong) NSString *log;   // strong：赋值后还会继续 append，copy 会快照成空串
/// 实际写入的两个文件（成功时有值）。
@property (nonatomic, copy, nullable) NSString *keyFile;
@property (nonatomic, copy, nullable) NSString *itemFile;
@end

/// 某个实验 key 在本地缓存里的当前状态。
@interface WCExptKeyState : NSObject
/// exptappkey.cache 里是否存在这个 key。
@property (nonatomic) BOOL exists;
/// key 映射到的 exptId（NSString）。
@property (nonatomic, copy, nullable) NSString *exptId;
/// exptappitem.cache 里该 exptId 对应的原始 item 字节（用于还原）。
@property (nonatomic, copy, nullable) NSData *itemBytes;
/// item.exptArgs 里该 key 的当前值。
@property (nonatomic, copy, nullable) NSString *value;
@property (nonatomic, strong) NSString *log;   // strong：赋值后还会继续 append，copy 会快照成空串
@end

@interface WCExptInsert : NSObject

/// 新条目使用的固定 exptId（两个 map 必须一致）。
+ (NSString *)defaultExptId;

/// 校验一份容器数据是否是「容器长度头 + 规整的 length-delimited 键值对」：
/// 两种形态（带头 / 无头）都试，必须能恰好用完所有字节。
/// 插入前必须通过，否则说明文件结构与预期不符，拒绝操作。
+ (BOOL)validateContainer:(NSData *)data;

/// 往容器数据末尾追加一条 key→value，返回新数据。
/// valueBytes 已经是该 value 的完整编码（字符串即其 UTF-8 字节）。
/// 追加前会先 validateContainer；校验不过返回 nil。
+ (nullable NSData *)container:(NSData *)data
                  byAppendingKey:(NSString *)key
                   valueBytes:(NSData *)valueBytes;

/// 生成 MMExptItem 的 protobuf 字节。
/// exptArgs 固定为 {key: value}；startTimeSec/endTimeSec 填 0 表示永不过期。
+ (NSData *)encodeItemWithExptId:(uint32_t)exptId
                             key:(NSString *)key
                           value:(NSString *)value;

/// 端到端插入：往 mmexpt 目录的 exptappkey.cache / exptappitem.cache 各加一条。
/// 会自动备份、写入、回读校验，失败自动回滚。
/// 微信必须已完全退出，否则微信会把内存里的实验表写回磁盘覆盖修改。
+ (WCExptInsertResult *)insertKey:(NSString *)key
                            value:(NSString *)value
                       inDirectory:(NSString *)dir;

/// 为「微信还没落盘实验表、mmexpt 根本不存在」的情况做准备：
/// 创建 mmexpt 目录，并放两个 0 字节的缓存文件。
///
/// 0 字节在本工程里是明确的合法空容器（ParseContainer 对 len == 0 直接放行，
/// 并在写出时补一个 varint 容器头），所以之后「开」可以直接往里面写。
/// 目录名必须是 mmexpt；已存在的文件只要有非 0 字节就整体拒绝，不覆盖任何数据。
+ (WCExptInsertResult *)prepareEmptyDirectory:(NSString *)dir;

#pragma mark - 开关（写入 / 还原）

/// 读取某个 key 的当前状态（是否存在、exptId、原始 item 字节、当前值）。
+ (WCExptKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir;

/// 幂等写入：key 不存在就插入，已存在就覆盖它的 item（exptArgs = {key: value}）。
/// 自动备份、写入、回读校验，失败自动回滚。
+ (WCExptInsertResult *)writeKey:(NSString *)key
                           value:(NSString *)value
                      inDirectory:(NSString *)dir;

/// 还原到修改前的状态。
/// itemBytes 为 nil 表示这个 key 原本不存在 → 从两个 map 里删掉；
/// 否则把 item 恢复成原字节，并保证 key→exptId 映射存在。
+ (WCExptInsertResult *)restoreKey:(NSString *)key
                            exptId:(NSString *)exptId
                         itemBytes:(nullable NSData *)itemBytes
                        inDirectory:(NSString *)dir;

#pragma mark - 诊断

/// 对 mmexpt 目录下的两个缓存做字节级取证：完整 hexdump + 逐偏移结构探测。
/// 只读，不写任何数据。用于在解析失败时确认真实文件结构。
/// maxDumpBytes：每个文件最多 dump 的字节数（0 表示不限）。
+ (NSString *)diagnoseDirectory:(NSString *)dir maxDumpBytes:(NSUInteger)maxDumpBytes;

/// 验证某个 key 在两个 map 里的状态，并把它与文件中真实下发的条目逐字段对比，
/// 最后按微信的判定条件（exptId 非 0 / isReady / exptArgs 存在 / exptId 一致性）逐项核对。
/// 只读，不写任何数据。定位「写进去了但微信不认」的核心手段。
+ (NSString *)verifyKey:(NSString *)key inDirectory:(NSString *)dir;

@end

NS_ASSUME_NONNULL_END
