//
//  ExptInsert.m
//

#import "ExptInsert.h"
#import "ExptStore.h"
#import "WCSandbox.h"

#include <stdint.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

NSString *const WCExptInsertKeyFile  = @"exptappkey.cache";
NSString *const WCExptInsertItemFile = @"exptappitem.cache";

static const NSUInteger kMaxContainerSize = 64 * 1024 * 1024;

@implementation WCExptInsertResult
@end

@implementation WCExptKeyState
@end

/// 新条目使用的固定 exptId：只要两个 map 里一致即可，取值不参与逻辑。
/// 用一个不易与真实下发 id 冲突的数。
static const uint32_t kDefaultExptId = 0x7FFFFFF0u;

#pragma mark - protobuf 基础写入

static void PBAppendVarint(NSMutableData *out, uint64_t value) {
    uint8_t buf[10];
    NSUInteger n = 0;
    do {
        uint8_t byte = (uint8_t)(value & 0x7F);
        value >>= 7;
        if (value) byte |= 0x80;
        buf[n++] = byte;
    } while (value);
    [out appendBytes:buf length:n];
}

/// field number + wire type 的 tag。
static void PBAppendTag(NSMutableData *out, uint32_t number, uint32_t wireType) {
    PBAppendVarint(out, ((uint64_t)number << 3) | wireType);
}

/// varint 字段（wireType 0）。
static void PBAppendVarintField(NSMutableData *out, uint32_t number, uint64_t value) {
    PBAppendTag(out, number, 0);
    PBAppendVarint(out, value);
}

/// length-delimited 字段（wireType 2）。
static void PBAppendBytesField(NSMutableData *out, uint32_t number, NSData *payload) {
    PBAppendTag(out, number, 2);
    PBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

/// 裸 length-delimited 元素（容器内元素，无 field number）。
static void PBAppendBareElement(NSMutableData *out, NSData *payload) {
    PBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

#pragma mark - 容器解析

/// 读一个 varint。失败返回 NO。
static BOOL ReadVarint(const uint8_t *b, NSUInteger len, NSUInteger *off, uint64_t *out) {
    uint64_t value = 0;
    int shift = 0;
    while (*off < len) {
        uint8_t byte = b[(*off)++];
        value |= (uint64_t)(byte & 0x7F) << shift;
        if ((byte & 0x80) == 0) { *out = value; return YES; }
        shift += 7;
        if (shift > 63) return NO;
    }
    return NO;
}

/// 一个 varint 值编码后占多少字节（诊断用）。
static NSUInteger VarintSize(long long value) {
    if (value < 0) return 0;
    NSUInteger n = 1;
    uint64_t v = (uint64_t)value;
    while (v >= 0x80) { v >>= 7; n++; }
    return n;
}

/// 只看不消耗地读一个 varint（诊断用）。失败返回 -1。
static long long ReadVarintPeek(const uint8_t *b, NSUInteger len, NSUInteger off) {
    uint64_t value = 0;
    int shift = 0;
    NSUInteger o = off;
    while (o < len) {
        uint8_t byte = b[o++];
        value |= (uint64_t)(byte & 0x7F) << shift;
        if ((byte & 0x80) == 0) return (long long)value;
        shift += 7;
        if (shift > 63) return -1;
    }
    return -1;
}

/// 解析一条裸 length-delimited 元素。成功时 *off 前进到元素末尾。
static BOOL ReadBareElement(const uint8_t *b, NSUInteger len, NSUInteger *off, NSData **payload) {
    uint64_t size = 0;
    NSUInteger start = *off;
    if (!ReadVarint(b, len, off, &size)) return NO;
    if (size > len || *off + (NSUInteger)size > len) return NO;
    NSData *p = [NSData dataWithBytes:(b + *off) length:(NSUInteger)size];
    *off += (NSUInteger)size;
    if (payload) *payload = p;
    (void)start;
    return YES;
}

#pragma mark - 实现

/// 容器头信息。
typedef struct {
    /// 文件开头是否存在「容器长度头」（varint）。
    /// 微信解码器 decodeOneDictionary…ignoreSize:1 会先读一个 varint，
    /// 再把 limit 设成「数据总长 - 该 varint 自身长度」，所以头必须存在但值被忽略。
    BOOL hasHeader;
    /// 头的值（仅诊断用）。
    uint64_t headerValue;
    /// 头占用的字节数。
    NSUInteger headerLength;
} WCContainerHeader;

/// 从 off 开始解析裸 key/value 对，必须恰好用完到 len。
static BOOL ParsePairs(const uint8_t *b,
                       NSUInteger len,
                       NSUInteger off,
                       NSMutableArray<NSData *> *_Nullable keys,
                       NSMutableArray<NSData *> *_Nullable values,
                       NSUInteger *_Nullable failOffset) {
    while (off < len) {
        NSData *k = nil;
        NSData *v = nil;
        NSUInteger before = off;
        if (!ReadBareElement(b, len, &off, &k)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        before = off;
        if (!ReadBareElement(b, len, &off, &v)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        if (keys) [keys addObject:k];
        if (values) [values addObject:v];
        if (keys.count > 400000) {
            if (failOffset) *failOffset = off;
            return NO;
        }
    }
    if (off != len) {
        if (failOffset) *failOffset = off;
        return NO;
    }
    return YES;
}

/// 头部字节的十六进制 + ASCII 预览，解析失败时写进日志。
static NSString *HexPreview(NSData *data, NSUInteger maxBytes) {
    NSUInteger n = MIN(data.length, maxBytes);
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString string];
    NSMutableString *ascii = [NSMutableString string];
    for (NSUInteger i = 0; i < n; i++) {
        [hex appendFormat:@"%02x ", b[i]];
        uint8_t c = b[i];
        [ascii appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? (char)c : '.'];
    }
    return [NSString stringWithFormat:@"%@| %@", hex, ascii];
}

/// 解析容器。成功返回 YES，并给出是否带容器头。
/// 依次尝试：① 开头有容器长度头（微信实际形态）② 纯裸序列（兼容）。
static BOOL ParseContainer(NSData *data,
                           NSMutableArray<NSData *> *_Nullable keys,
                           NSMutableArray<NSData *> *_Nullable values,
                           WCContainerHeader *_Nullable header,
                           NSString *_Nullable *_Nullable error) {
    if (!data) {
        if (error) *error = @"数据为空";
        return NO;
    }
    if (data.length > kMaxContainerSize) {
        if (error) *error = @"文件过大";
        return NO;
    }
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    WCContainerHeader h = {NO, 0, 0};

    if (len == 0) {
        // 空文件 = 合法空容器。写出时必须补一个容器头（解码器会先读一个 varint）。
        h.hasHeader = YES;
        if (header) *header = h;
        return YES;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    NSUInteger failA = 0;
    NSUInteger failB = 0;

    // 变体 A：开头有容器长度头。
    NSUInteger off = 0;
    uint64_t hv = 0;
    if (ReadVarint(b, len, &off, &hv) && ParsePairs(b, len, off, ks, vs, &failA)) {
        h.hasHeader = YES;
        h.headerValue = hv;
        h.headerLength = off;
        if (keys) [keys addObjectsFromArray:ks];
        if (values) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    // 变体 B：没有头，直接是裸序列。
    [ks removeAllObjects];
    [vs removeAllObjects];
    if (ParsePairs(b, len, 0, ks, vs, &failB)) {
        if (keys) [keys addObjectsFromArray:ks];
        if (values) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    if (error) {
        *error = [NSString stringWithFormat:
                  @"两种结构都解析失败（带头：在偏移 %lu 中断；无头：在偏移 %lu 中断）。"
                  @"文件 %lu 字节，开头：%@",
                  (unsigned long)failA, (unsigned long)failB,
                  (unsigned long)len, HexPreview(data, 48)];
    }
    return NO;
}

/// 重新编码容器。withHeader=YES 时在开头写「varint(内容长度)」。
/// 微信追加元素时是往文件尾直接拼裸元素，不会回头改头；
/// 但整文件重写（首次创建 / appendArray:toFile:）会带一个长度头，
/// 而 appendArray:toFile: 校验过 len == varintSize + varintValue，
/// 说明头的值 = 头之后的内容长度。解码侧 ignoreSize:1 会忽略这个值，
/// 所以我们按「头 = 内容长度」重建，两种解码方式都安全。
static NSData *EncodeContainer(NSArray<NSData *> *keys,
                               NSArray<NSData *> *values,
                               BOOL withHeader) {
    NSMutableData *body = [NSMutableData data];
    for (NSUInteger i = 0; i < keys.count && i < values.count; i++) {
        PBAppendBareElement(body, keys[i]);
        PBAppendBareElement(body, values[i]);
    }
    if (!withHeader) return body;
    NSMutableData *out = [NSMutableData data];
    PBAppendVarint(out, (uint64_t)body.length);
    [out appendData:body];
    return out;
}

/// 从 MMExptItem 的 protobuf 字节里取出 field 6（exptArgs）的 payload。
static NSData *ItemExptArgsPayload(NSData *item) {
    if (!item.length) return nil;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;
    while (off < len) {
        uint64_t tag = 0;
        if (!ReadVarint(b, len, &off, &tag)) return nil;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!ReadVarint(b, len, &off, &v)) return nil;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!ReadVarint(b, len, &off, &size)) return nil;
            if (size > len || off + (NSUInteger)size > len) return nil;
            if (field == 6) {
                return [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            }
            off += (NSUInteger)size;
        } else if (wire == 5) {
            if (off + 4 > len) return nil;
            off += 4;
        } else if (wire == 1) {
            if (off + 8 > len) return nil;
            off += 8;
        } else {
            return nil;
        }
    }
    return nil;
}

/// 在裸序列里按 key 找 value（UTF-8 字符串）。
/// exptArgs 作为字典属性解码时走 ignoreSize:0，字段自带的长度 varint 已经
/// 被外层读掉，所以这里的内容是纯裸对；为容错再退一步尝试带头的形态。
static NSString *ValueForKeyInBareSequence(NSData *seq, NSData *keyBytes) {
    if (!seq.length || !keyBytes.length) return nil;
    const uint8_t *b = (const uint8_t *)seq.bytes;
    NSUInteger len = seq.length;
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    if (!ParsePairs(b, len, 0, ks, vs, NULL)) {
        [ks removeAllObjects];
        [vs removeAllObjects];
        NSUInteger off = 0;
        uint64_t hv = 0;
        if (!ReadVarint(b, len, &off, &hv) || !ParsePairs(b, len, off, ks, vs, NULL)) {
            return nil;
        }
    }
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) {
            return [[NSString alloc] initWithData:vs[i] encoding:NSUTF8StringEncoding];
        }
    }
    return nil;
}

#pragma mark - 诊断：hexdump 与结构探测

/// 标准 hexdump（offset + 16 字节十六进制 + ASCII）。
static NSString *HexDump(NSData *data, NSUInteger maxBytes) {
    NSUInteger n = MIN(data.length, maxBytes);
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger line = 0; line < n; line += 16) {
        NSUInteger cnt = MIN(16, n - line);
        [out appendFormat:@"%08lx  ", (unsigned long)line];
        for (NSUInteger i = 0; i < 16; i++) {
            if (i < cnt) [out appendFormat:@"%02x ", b[line + i]];
            else [out appendString:@"   "];
            if (i == 7) [out appendString:@" "];
        }
        [out appendString:@" |"];
        for (NSUInteger i = 0; i < cnt; i++) {
            uint8_t c = b[line + i];
            [out appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? (char)c : '.'];
        }
        [out appendString:@"|\n"];
    }
    if (data.length > n) {
        [out appendFormat:@"... 省略 %lu 字节（文件共 %lu 字节）\n",
         (unsigned long)(data.length - n), (unsigned long)data.length];
    }
    return out;
}

/// 把字节尽量渲染成可读文本（用于展示解析出的 key/value）。
static NSString *PreviewBytes(NSData *d) {
    if (!d.length) return @"(空)";
    NSUInteger n = MIN(d.length, (NSUInteger)64);
    NSString *s = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(0, n)]
                                        encoding:NSUTF8StringEncoding];
    NSMutableString *hex = [NSMutableString string];
    const uint8_t *b = (const uint8_t *)d.bytes;
    for (NSUInteger i = 0; i < MIN(n, (NSUInteger)24); i++) [hex appendFormat:@"%02x ", b[i]];
    if (d.length > n) [hex appendString:@"..."];
    if (s && s.length) {
        return [NSString stringWithFormat:@"\"%@\"%@ [%@]",
                s, (d.length > n ? @"…" : @""), hex];
    }
    return [NSString stringWithFormat:@"<二进制 %lu 字节> [%@]", (unsigned long)d.length, hex];
}

/// 从 start 开始按「裸 length-delimited 对」逐条解析，输出前若干条的解读。
/// 这是探测真实结构的主力：能解析到多远、每条是什么，一目了然。
static NSString *ProbePairs(NSData *data, NSUInteger start, NSUInteger maxPairs) {
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger off = start;
    NSMutableString *out = [NSMutableString string];
    NSUInteger index = 0;
    while (off < len && index < maxPairs) {
        NSUInteger pairStart = off;
        NSData *k = nil;
        NSData *v = nil;
        NSUInteger afterKey = off;
        if (!ReadBareElement(b, len, &off, &k)) {
            [out appendFormat:@"  #%lu @%lu: 读 key 失败 —— varint 长度 = %llu，"
             @"但剩余只有 %lu 字节\n",
             (unsigned long)index, (unsigned long)pairStart,
             (unsigned long long)ReadVarintPeek(b, len, pairStart),
             (unsigned long)(len - pairStart)];
            return out;
        }
        afterKey = off;
        if (!ReadBareElement(b, len, &off, &v)) {
            [out appendFormat:@"  #%lu @%lu: key=%@ 读 value 失败 —— varint 长度 = %llu，"
             @"但剩余只有 %lu 字节\n",
             (unsigned long)index, (unsigned long)pairStart, PreviewBytes(k),
             (unsigned long long)ReadVarintPeek(b, len, afterKey),
             (unsigned long)(len - afterKey)];
            return out;
        }
        [out appendFormat:@"  #%lu @%lu: key=%@\n         val=%@\n",
         (unsigned long)index, (unsigned long)pairStart, PreviewBytes(k), PreviewBytes(v)];
        index++;
    }
    if (off == len) {
        [out appendFormat:@"  → 恰好解析到文件末尾（%lu 字节），共 %lu 对\n",
         (unsigned long)len, (unsigned long)index];
    } else {
        [out appendFormat:@"  → 已解析 %lu 对，停在偏移 %lu（剩余 %lu 字节未解释）\n",
         (unsigned long)index, (unsigned long)off, (unsigned long)(len - off)];
    }
    return out;
}

@implementation WCExptInsert

+ (NSString *)defaultExptId {
    return [NSString stringWithFormat:@"%u", kDefaultExptId];
}

+ (BOOL)validateContainer:(NSData *)data {
    NSString *error = nil;
    BOOL ok = ParseContainer(data, nil, nil, NULL, &error);
    if (!ok) NSLog(@"[WeGlass] 容器校验失败：%@", error);
    return ok;
}

+ (NSData *)container:(NSData *)data
        byAppendingKey:(NSString *)key
           valueBytes:(NSData *)valueBytes {
    if (!data || !key.length || !valueBytes.length) return nil;

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    WCContainerHeader header = {NO, 0, 0};
    if (!ParseContainer(data, ks, vs, &header, NULL)) return nil;

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    if (!keyBytes.length) return nil;
    [ks addObject:keyBytes];
    [vs addObject:valueBytes];
    return EncodeContainer(ks, vs, header.hasHeader);
}

+ (NSData *)encodeItemWithExptId:(uint32_t)exptId
                             key:(NSString *)key
                           value:(NSString *)value {
    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *valueBytes = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];

    // exptArgs 是 NSDictionary<NSString,NSString>，与顶层容器同样是裸 length-delimited 序列。
    NSMutableData *args = [NSMutableData data];
    PBAppendBareElement(args, keyBytes);
    PBAppendBareElement(args, valueBytes);

    NSMutableData *item = [NSMutableData data];
    PBAppendVarintField(item, 1, exptId);   // exptId
    PBAppendVarintField(item, 2, 0);        // groupId
    PBAppendVarintField(item, 3, 0);        // exptSeq
    PBAppendVarintField(item, 4, 0);        // startTimeSec = 0（立即生效）
    PBAppendVarintField(item, 5, 0);        // endTimeSec = 0（永不过期）
    PBAppendBytesField(item, 6, args);      // exptArgs = {key: value}
    PBAppendVarintField(item, 7, 0);        // exptType
    PBAppendVarintField(item, 8, 0);        // subType
    PBAppendVarintField(item, 10, 0);       // fromSystem = 0（非系统实验，走 app 实验路径）
    PBAppendVarintField(item, 11, 0);       // bucketSrc
    PBAppendVarintField(item, 13, 0);       // useFlag = 0
    return item;
}

#pragma mark - 端到端插入

/// 读文件 + 校验 + 追加 + 备份 + 写入 + 回读。失败返回 NO 并把原因写进 log。
+ (BOOL)patchFile:(NSString *)path
             name:(NSString *)name
             data:(NSData *)newData
              log:(NSMutableString *)log {
    NSData *original = [WCExptStore readFile:path diagnostic:nil];
    if (!original) {
        [log appendFormat:@"%@: 读取失败\n", name];
        return NO;
    }
    [log appendFormat:@"%@: 原 %lu 字节 → 新 %lu 字节\n",
     name, (unsigned long)original.length, (unsigned long)newData.length];

    // 备份（用原内容）。
    NSString *backupRoot = [WCExptStore backupRoot];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *stamp = [formatter stringFromDate:NSDate.date];
    NSString *folder = [backupRoot stringByAppendingPathComponent:stamp];
    [NSFileManager.defaultManager createDirectoryAtPath:folder
                           withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *backupPath = [folder stringByAppendingPathComponent:name];
    if (![original writeToFile:backupPath atomically:YES]) {
        [log appendFormat:@"%@: 备份失败，已中止\n", name];
        return NO;
    }
    [log appendFormat:@"%@: 已备份到 %@\n", name, backupPath];

    NSString *writeDiag = nil;
    if (![WCExptStore writeData:newData toPath:path diagnostic:&writeDiag]) {
        [log appendFormat:@"%@: 写入失败（%@）\n", name, writeDiag ?: @"未知"];
        return NO;
    }

    NSData *verify = [WCExptStore readFile:path diagnostic:nil];
    if (![verify isEqualToData:newData]) {
        [log appendFormat:@"%@: 回读校验不一致，自动还原\n", name];
        [WCExptStore writeData:original toPath:path diagnostic:nil];
        return NO;
    }
    [log appendFormat:@"%@: 写入并回读校验通过\n", name];
    return YES;
}

+ (WCExptInsertResult *)insertKey:(NSString *)key
                            value:(NSString *)value
                       inDirectory:(NSString *)dir {
    WCExptInsertResult *result = [WCExptInsertResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !value.length) {
        result.log = @"key 或 value 为空";
        return result;
    }

    // exptId 用固定值：只要在两个 map 里一致即可，取值不参与逻辑。
    const uint32_t exptId = kDefaultExptId;
    NSString *exptIdString = [self defaultExptId];

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];

    // ── 1. exptappkey.cache：key → exptId（NSString）──
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    if (!keyData) {
        result.log = [NSString stringWithFormat:@"读取 %@ 失败", WCExptInsertKeyFile];
        return result;
    }
    NSString *keyParseError = nil;
    if (!ParseContainer(keyData, nil, nil, NULL, &keyParseError)) {
        result.log = [NSString stringWithFormat:
                      @"%@ 的结构无法解析，为避免写坏实验缓存已拒绝操作。\n%@",
                      WCExptInsertKeyFile, keyParseError];
        return result;
    }
    // 已存在则不重复插入。
    if ([keyData rangeOfData:[key dataUsingEncoding:NSUTF8StringEncoding]
                     options:0
                       range:NSMakeRange(0, keyData.length)].location != NSNotFound) {
        result.log = [NSString stringWithFormat:@"%@ 里已存在该 key，无需插入。"
                      @"请改用「扫描 → 改为 1」。", WCExptInsertKeyFile];
        return result;
    }
    NSData *newKeyData = [self container:keyData
                          byAppendingKey:key
                              valueBytes:[exptIdString dataUsingEncoding:NSUTF8StringEncoding]];
    if (!newKeyData) {
        result.log = @"生成 exptappkey.cache 新内容失败";
        return result;
    }

    // ── 2. exptappitem.cache：exptId → MMExptItem ──
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!itemData) {
        result.log = [NSString stringWithFormat:@"读取 %@ 失败", WCExptInsertItemFile];
        return result;
    }
    NSString *itemParseError = nil;
    if (!ParseContainer(itemData, nil, nil, NULL, &itemParseError)) {
        result.log = [NSString stringWithFormat:
                      @"%@ 的结构无法解析，为避免写坏实验缓存已拒绝操作。\n%@",
                      WCExptInsertItemFile, itemParseError];
        return result;
    }
    NSData *itemBytes = [self encodeItemWithExptId:exptId key:key value:value];
    NSData *newItemData = [self container:itemData
                           byAppendingKey:exptIdString
                               valueBytes:itemBytes];
    if (!newItemData) {
        result.log = @"生成 exptappitem.cache 新内容失败";
        return result;
    }

    // ── 3. 写入（先 item 后 key：中途失败时 key 侧不会出现悬空引用）──
    [log appendFormat:@"插入 key = %@\nvalue = %@\nexptId = %@\n\n", key, value, exptIdString];
    if (![self patchFile:itemPath name:WCExptInsertItemFile data:newItemData log:log]) {
        result.log = log;
        return result;
    }
    if (![self patchFile:keyPath name:WCExptInsertKeyFile data:newKeyData log:log]) {
        // key 侧失败：把 item 侧也回滚，避免出现孤立 item。
        [log appendString:@"key 侧写入失败，回滚 item 侧\n"];
        [WCExptStore writeData:itemData toPath:itemPath diagnostic:nil];
        result.log = log;
        return result;
    }

    [log appendString:@"\n插入完成。\n"
                       @"请确认微信已完全退出（上滑清后台），然后冷启动微信。\n"
                       @"若微信正在运行，它会把内存里的实验表写回磁盘覆盖本次修改。\n"];
    result.ok = YES;
    result.keyFile = keyPath;
    result.itemFile = itemPath;
    result.log = log;
    return result;
}

+ (WCExptInsertResult *)prepareEmptyDirectory:(NSString *)dir {
    WCExptInsertResult *result = [WCExptInsertResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (dir.length == 0) {
        result.log = @"目录为空";
        return result;
    }
    if (![dir.lastPathComponent isEqualToString:@"mmexpt"]) {
        result.log = [NSString stringWithFormat:@"拒绝：目标目录名不是 mmexpt（%@）", dir];
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];

    // 1. 先检查再动手：只要有一个文件不是 0 字节，整体拒绝，不覆盖任何数据。
    for (NSString *path in @[keyPath, itemPath]) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0) continue;   // 不存在，待会创建
        if (!S_ISREG(st.st_mode) || st.st_size != 0) {
            [log appendFormat:@"%@ 已存在且非空，拒绝覆盖。\n", path.lastPathComponent];
            result.log = log;
            return result;
        }
    }

    // 2. 拿令牌：从父目录逐级向上试（令牌覆盖整棵子树）。
    NSString *grantedAt = nil;
    int64_t token = -1;
    NSString *candidate = dir.stringByDeletingLastPathComponent;
    for (int i = 0; i < 4 && candidate.length > 1; i++) {
        int64_t handle = WCGrantAccess(candidate, NULL);
        if (handle >= 0) { token = handle; grantedAt = candidate; break; }
        NSString *up = candidate.stringByDeletingLastPathComponent;
        if ([up isEqualToString:candidate] || [up.lastPathComponent isEqualToString:@"Application"]) break;
        candidate = up;
    }
    [log appendFormat:@"授权：%@\n", grantedAt ?: @"失败（父目录 / Caches / 容器根都签不出令牌）"];
    if (token < 0) {
        result.log = log;
        return result;
    }

    // 3. 建目录。
    struct stat dirStat;
    if (lstat(dir.fileSystemRepresentation, &dirStat) == 0) {
        if (!S_ISDIR(dirStat.st_mode)) {
            [log appendFormat:@"%@ 已存在但不是目录，拒绝。\n", dir];
            WCReleaseAccess(token);
            result.log = log;
            return result;
        }
        [log appendFormat:@"目录已存在：%@\n", dir];
    } else if (mkdir(dir.fileSystemRepresentation, 0755) == 0) {
        [log appendFormat:@"已创建目录：%@\n", dir];
    } else {
        [log appendFormat:@"创建目录失败 errno=%d (%s)\n", errno, strerror(errno)];
        WCReleaseAccess(token);
        result.log = log;
        return result;
    }

    // 4. 建空文件（0 字节 = 合法空容器）。
    BOOL ok = YES;
    for (NSString *path in @[keyPath, itemPath]) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0) {
            [log appendFormat:@"%@ 已存在（0 字节），保留\n", path.lastPathComponent];
            continue;
        }
        int fd = open(path.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0644);
        if (fd < 0) {
            [log appendFormat:@"创建 %@ 失败 errno=%d (%s)\n",
             path.lastPathComponent, errno, strerror(errno)];
            ok = NO;
            break;
        }
        close(fd);
        [log appendFormat:@"已创建 %@（0 字节空容器）\n", path.lastPathComponent];
    }

    // 5. 用正常读取路径回读确认。
    if (ok) {
        for (NSString *path in @[keyPath, itemPath]) {
            NSData *data = [WCExptStore readFile:path diagnostic:nil];
            if (!data) {
                [log appendFormat:@"%@ 回读失败\n", path.lastPathComponent];
                ok = NO;
            }
        }
    }

    WCReleaseAccess(token);
    if (!ok) {
        result.log = log;
        return result;
    }

    [log appendString:@"\n完成。两个文件都是 0 字节空容器，"
                       @"去「开关」页打开时会写入并自动补上容器头。\n"
                       @"微信必须完全退出后再操作，冷启动才会读到。\n"];
    result.ok = YES;
    result.keyFile = keyPath;
    result.itemFile = itemPath;
    result.log = log;
    return result;
}

#pragma mark - 开关（写入 / 还原）

+ (WCExptKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir {
    WCExptKeyState *state = [WCExptKeyState new];
    NSMutableString *log = [NSMutableString string];
    state.log = log;
    if (!key.length || !dir.length) {
        [log appendString:@"参数为空\n"];
        return state;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    if (!keyData) {
        [log appendFormat:@"读取 %@ 失败\n", WCExptInsertKeyFile];
        return state;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    NSString *keyParseError = nil;
    if (!ParseContainer(keyData, ks, vs, NULL, &keyParseError)) {
        [log appendFormat:@"%@ 的结构无法解析：%@\n", WCExptInsertKeyFile, keyParseError];
        return state;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *exptIdBytes = nil;
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) {
            state.exists = YES;
            exptIdBytes = vs[i];
            state.exptId = [[NSString alloc] initWithData:vs[i] encoding:NSUTF8StringEncoding];
            break;
        }
    }
    if (!state.exists) {
        [log appendFormat:@"%@ 不在 %@ 里（共 %lu 条）\n",
         key, WCExptInsertKeyFile, (unsigned long)ks.count];
        return state;
    }
    [log appendFormat:@"%@ → exptId %@\n", key, state.exptId ?: @"(无法解码)"];

    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!itemData) {
        [log appendFormat:@"读取 %@ 失败\n", WCExptInsertItemFile];
        return state;
    }
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    NSString *itemParseError = nil;
    if (!ParseContainer(itemData, iks, ivs, NULL, &itemParseError)) {
        [log appendFormat:@"%@ 的结构无法解析：%@\n", WCExptInsertItemFile, itemParseError];
        return state;
    }
    for (NSUInteger i = 0; i < iks.count; i++) {
        if (exptIdBytes && [iks[i] isEqualToData:exptIdBytes]) {
            state.itemBytes = ivs[i];
            break;
        }
    }
    if (!state.itemBytes) {
        [log appendFormat:@"%@ 里没有 exptId %@ 对应的条目\n", WCExptInsertItemFile, state.exptId ?: @"?"];
        return state;
    }

    NSData *args = ItemExptArgsPayload(state.itemBytes);
    if (!args) {
        [log appendString:@"item 里没有 exptArgs（field 6）\n"];
        return state;
    }
    state.value = ValueForKeyInBareSequence(args, keyBytes);
    [log appendFormat:@"当前值：%@\n", state.value ?: @"(exptArgs 里没有这个 key)"];
    return state;
}

+ (WCExptInsertResult *)writeKey:(NSString *)key
                           value:(NSString *)value
                      inDirectory:(NSString *)dir {
    WCExptInsertResult *result = [WCExptInsertResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !value.length || !dir.length) {
        result.log = @"参数为空";
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        result.log = [NSString stringWithFormat:@"读取缓存失败（%@ / %@）",
                      WCExptInsertKeyFile, WCExptInsertItemFile];
        return result;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCContainerHeader keyHeader = {NO, 0, 0};
    WCContainerHeader itemHeader = {NO, 0, 0};
    NSString *keyParseError = nil;
    NSString *itemParseError = nil;
    if (!ParseContainer(keyData, ks, kvs, &keyHeader, &keyParseError)) {
        result.log = [NSString stringWithFormat:@"%@ 无法解析，为避免写坏已拒绝操作。\n%@",
                      WCExptInsertKeyFile, keyParseError];
        return result;
    }
    if (!ParseContainer(itemData, iks, ivs, &itemHeader, &itemParseError)) {
        result.log = [NSString stringWithFormat:@"%@ 无法解析，为避免写坏已拒绝操作。\n%@",
                      WCExptInsertItemFile, itemParseError];
        return result;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];

    [log appendFormat:@"结构：%@ %@（%lu 条），%@ %@（%lu 条）\n\n",
     WCExptInsertKeyFile,
     keyHeader.hasHeader ? [NSString stringWithFormat:@"带容器头 %llu", keyHeader.headerValue] : @"无容器头",
     (unsigned long)ks.count,
     WCExptInsertItemFile,
     itemHeader.hasHeader ? [NSString stringWithFormat:@"带容器头 %llu", itemHeader.headerValue] : @"无容器头",
     (unsigned long)iks.count];

    // key → exptId：已存在就沿用，不存在就分配固定 exptId 并追加。
    NSString *exptIdString = nil;
    NSUInteger keyIndex = NSNotFound;
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) {
            keyIndex = i;
            exptIdString = [[NSString alloc] initWithData:kvs[i] encoding:NSUTF8StringEncoding];
            break;
        }
    }
    BOOL needKeyWrite = NO;
    if (keyIndex == NSNotFound) {
        exptIdString = [self defaultExptId];
        [ks addObject:keyBytes];
        [kvs addObject:[exptIdString dataUsingEncoding:NSUTF8StringEncoding]];
        needKeyWrite = YES;
    }
    if (!exptIdString.length) {
        result.log = @"exptId 无法解码，拒绝操作";
        return result;
    }

    // item：已存在就覆盖，不存在就追加。
    NSData *itemBytes = [self encodeItemWithExptId:(uint32_t)exptIdString.integerValue
                                               key:key
                                             value:value];
    NSData *exptIdBytes = [exptIdString dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger itemIndex = NSNotFound;
    for (NSUInteger i = 0; i < iks.count; i++) {
        if ([iks[i] isEqualToData:exptIdBytes]) { itemIndex = i; break; }
    }
    if (itemIndex == NSNotFound) {
        [iks addObject:exptIdBytes];
        [ivs addObject:itemBytes];
    } else {
        ivs[itemIndex] = itemBytes;
    }

    NSData *newItemData = EncodeContainer(iks, ivs, itemHeader.hasHeader);
    NSData *newKeyData = needKeyWrite ? EncodeContainer(ks, kvs, keyHeader.hasHeader) : nil;

    [log appendFormat:@"写入 %@ = %@（exptId %@，%@）\n\n",
     key, value, exptIdString,
     itemIndex == NSNotFound ? @"新增 item" : @"覆盖 item"];

    if (![self patchFile:itemPath name:WCExptInsertItemFile data:newItemData log:log]) {
        result.log = log;
        return result;
    }
    if (newKeyData) {
        if (![self patchFile:keyPath name:WCExptInsertKeyFile data:newKeyData log:log]) {
            [log appendString:@"key 侧写入失败，回滚 item 侧\n"];
            [WCExptStore writeData:itemData toPath:itemPath diagnostic:nil];
            result.log = log;
            return result;
        }
    } else {
        [log appendFormat:@"%@ 无需改动（key 已存在）\n", WCExptInsertKeyFile];
    }

    [log appendString:@"\n完成。请确认微信已完全退出（上滑清后台），然后冷启动微信。\n"];
    result.ok = YES;
    result.keyFile = keyPath;
    result.itemFile = itemPath;
    result.log = log;
    return result;
}

+ (WCExptInsertResult *)restoreKey:(NSString *)key
                            exptId:(NSString *)exptId
                         itemBytes:(NSData *)itemBytes
                        inDirectory:(NSString *)dir {
    WCExptInsertResult *result = [WCExptInsertResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !dir.length) {
        result.log = @"参数为空";
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        result.log = [NSString stringWithFormat:@"读取缓存失败（%@ / %@）",
                      WCExptInsertKeyFile, WCExptInsertItemFile];
        return result;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCContainerHeader keyHeader = {NO, 0, 0};
    WCContainerHeader itemHeader = {NO, 0, 0};
    NSString *keyParseError = nil;
    NSString *itemParseError = nil;
    if (!ParseContainer(keyData, ks, kvs, &keyHeader, &keyParseError)) {
        result.log = [NSString stringWithFormat:@"%@ 无法解析，为避免写坏已拒绝操作。\n%@",
                      WCExptInsertKeyFile, keyParseError];
        return result;
    }
    if (!ParseContainer(itemData, iks, ivs, &itemHeader, &itemParseError)) {
        result.log = [NSString stringWithFormat:@"%@ 无法解析，为避免写坏已拒绝操作。\n%@",
                      WCExptInsertItemFile, itemParseError];
        return result;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSString *effectiveId = exptId.length ? exptId : [self defaultExptId];
    NSData *exptIdBytes = [effectiveId dataUsingEncoding:NSUTF8StringEncoding];

    NSData *newKeyData = nil;
    NSData *newItemData = nil;

    if (itemBytes == nil) {
        // 原本不存在 → 从两个 map 里删掉。
        [log appendFormat:@"还原：删除 %@（原本不存在）\n\n", key];
        NSUInteger removed = 0;
        for (NSInteger i = (NSInteger)ks.count - 1; i >= 0; i--) {
            if ([ks[(NSUInteger)i] isEqualToData:keyBytes]) {
                [ks removeObjectAtIndex:(NSUInteger)i];
                [kvs removeObjectAtIndex:(NSUInteger)i];
                removed++;
            }
        }
        NSUInteger removedItems = 0;
        for (NSInteger i = (NSInteger)iks.count - 1; i >= 0; i--) {
            if ([iks[(NSUInteger)i] isEqualToData:exptIdBytes]) {
                [iks removeObjectAtIndex:(NSUInteger)i];
                [ivs removeObjectAtIndex:(NSUInteger)i];
                removedItems++;
            }
        }
        [log appendFormat:@"key 侧删除 %lu 条，item 侧删除 %lu 条\n",
         (unsigned long)removed, (unsigned long)removedItems];
        if (!removed && !removedItems) {
            [log appendString:@"两个 map 里都没有这个 key，无需还原\n"];
            result.ok = YES;
            result.keyFile = keyPath;
            result.itemFile = itemPath;
            result.log = log;
            return result;
        }
        newKeyData = EncodeContainer(ks, kvs, keyHeader.hasHeader);
        newItemData = EncodeContainer(iks, ivs, itemHeader.hasHeader);
    } else {
        // 原本存在 → 把 item 恢复成原字节，并保证 key→exptId 映射还在。
        [log appendFormat:@"还原：把 %@ 的 item 恢复为原始字节（%lu 字节）\n\n",
         key, (unsigned long)itemBytes.length];
        NSUInteger itemIndex = NSNotFound;
        for (NSUInteger i = 0; i < iks.count; i++) {
            if ([iks[i] isEqualToData:exptIdBytes]) { itemIndex = i; break; }
        }
        if (itemIndex == NSNotFound) {
            [iks addObject:exptIdBytes];
            [ivs addObject:itemBytes];
        } else {
            ivs[itemIndex] = itemBytes;
        }
        newItemData = EncodeContainer(iks, ivs, itemHeader.hasHeader);

        BOOL keyExists = NO;
        for (NSUInteger i = 0; i < ks.count; i++) {
            if ([ks[i] isEqualToData:keyBytes]) { keyExists = YES; break; }
        }
        if (!keyExists) {
            [ks addObject:keyBytes];
            [kvs addObject:exptIdBytes];
            newKeyData = EncodeContainer(ks, kvs, keyHeader.hasHeader);
        }
    }

    // 先写 item，再写 key（key 侧失败时回滚 item，避免悬空引用）。
    if (newItemData && ![self patchFile:itemPath name:WCExptInsertItemFile data:newItemData log:log]) {
        result.log = log;
        return result;
    }
    if (newKeyData && ![self patchFile:keyPath name:WCExptInsertKeyFile data:newKeyData log:log]) {
        [log appendString:@"key 侧写入失败，回滚 item 侧\n"];
        [WCExptStore writeData:itemData toPath:itemPath diagnostic:nil];
        result.log = log;
        return result;
    }

    [log appendString:@"\n已还原到修改前的状态。请确认微信已完全退出，然后冷启动微信。\n"];
    result.ok = YES;
    result.keyFile = keyPath;
    result.itemFile = itemPath;
    result.log = log;
    return result;
}

/// 把一个 MMExptItem 的 protobuf 字节按字段号拆开，逐字段输出。
/// 未知字段也会列出（field 号 + wire type + 长度），用于发现 schema 差异。
static NSString *DescribeItem(NSData *item, NSString *label) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"%@（%lu 字节）\n", label, (unsigned long)item.length];
    if (!item.length) { [out appendString:@"  (空)\n"]; return out; }

    static NSString *const kNames[] = {
        nil, @"exptId", @"groupId", @"exptSeq", @"startTimeSec", @"endTimeSec",
        @"exptArgs", @"exptType", @"subType", @"exptCheckSum", @"fromSystem",
        @"bucketSrc", @"paramHashVal", @"useFlag", @"lastRptTimeSec"
    };
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;
    while (off < len) {
        uint64_t tag = 0;
        NSUInteger tagOff = off;
        if (!ReadVarint(b, len, &off, &tag)) {
            [out appendFormat:@"  @%lu: tag 读取失败\n", (unsigned long)tagOff];
            return out;
        }
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        NSString *name = (field < 15 && kNames[field]) ? kNames[field]
                                                       : [NSString stringWithFormat:@"field%u", field];
        if (wire == 0) {
            uint64_t v = 0;
            if (!ReadVarint(b, len, &off, &v)) {
                [out appendFormat:@"  %@: varint 读取失败\n", name];
                return out;
            }
            [out appendFormat:@"  %-14s = %llu  (field %u, varint)\n",
             name.UTF8String, (unsigned long long)v, field];
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!ReadVarint(b, len, &off, &size) || off + (NSUInteger)size > len) {
                [out appendFormat:@"  %@: 长度 %llu 越界（剩余 %lu）\n",
                 name, (unsigned long long)size, (unsigned long)(len - off)];
                return out;
            }
            NSData *payload = [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            off += (NSUInteger)size;
            if (field == 6) {
                [out appendFormat:@"  %-14s (field 6, %lu 字节) 嵌套字典：\n",
                 name.UTF8String, (unsigned long)payload.length];
                [out appendString:ProbePairs(payload, 0, 8)];
            } else {
                [out appendFormat:@"  %-14s (field %u, %lu 字节) %@\n",
                 name.UTF8String, field, (unsigned long)payload.length, PreviewBytes(payload)];
            }
        } else if (wire == 5) {
            if (off + 4 > len) { [out appendString:@"  fixed32 越界\n"]; return out; }
            uint32_t v = 0;
            memcpy(&v, b + off, 4);
            off += 4;
            [out appendFormat:@"  %-14s = %u  (field %u, fixed32)\n",
             name.UTF8String, v, field];
        } else if (wire == 1) {
            if (off + 8 > len) { [out appendString:@"  fixed64 越界\n"]; return out; }
            uint64_t v = 0;
            memcpy(&v, b + off, 8);
            off += 8;
            [out appendFormat:@"  %-14s = %llu  (field %u, fixed64)\n",
             name.UTF8String, (unsigned long long)v, field];
        } else {
            [out appendFormat:@"  field %u: 未知 wire type %u @%lu\n",
             field, wire, (unsigned long)tagOff];
            return out;
        }
    }
    [out appendFormat:@"  → 解析到末尾（%lu 字节）\n", (unsigned long)len];
    return out;
}

#pragma mark - 诊断实现

/// 对单个文件做完整取证。
+ (NSString *)diagnoseFile:(NSString *)path
                      name:(NSString *)name
              maxDumpBytes:(NSUInteger)maxDumpBytes {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"══════ %@ ══════\n", name];
    [out appendFormat:@"路径：%@\n", path];

    NSError *attrError = nil;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:&attrError];
    if (!attrs) {
        [out appendFormat:@"❌ 文件不存在或无法 stat：%@\n\n",
         attrError.localizedDescription ?: @"未知错误"];
        return out;
    }
    [out appendFormat:@"大小：%llu 字节\n", [attrs fileSize]];
    [out appendFormat:@"修改时间：%@\n", attrs[NSFileModificationDate]];

    NSString *readDiag = nil;
    NSData *data = [WCExptStore readFile:path diagnostic:&readDiag];
    if (!data) {
        [out appendFormat:@"❌ 读取失败：%@\n\n", readDiag ?: @"未知"];
        return out;
    }
    [out appendFormat:@"实际读到：%lu 字节\n\n", (unsigned long)data.length];

    if (data.length == 0) {
        [out appendString:@"（空文件）\n\n"];
        return out;
    }

    // ── 1. hexdump ──
    [out appendString:@"── hexdump ──\n"];
    [out appendString:HexDump(data, maxDumpBytes ?: data.length)];
    [out appendString:@"\n"];

    // ── 2. 开头 varint 解读 ──
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    [out appendString:@"── 开头 varint 解读 ──\n"];
    long long first = ReadVarintPeek(b, len, 0);
    [out appendFormat:@"  偏移 0 处的 varint = %lld（0x%llx）\n", first, (unsigned long long)MAX(first, 0)];
    [out appendFormat:@"  文件总长 = %lu；varint + 自身长度 = %lld\n",
     (unsigned long)len, first + (long long)VarintSize(first)];
    if (first >= 0 && first + (long long)VarintSize(first) == (long long)len) {
        [out appendString:@"  ✅ 吻合「容器长度头 = 头之后的内容长度」\n"];
    } else if (first >= 0 && first == (long long)len) {
        [out appendString:@"  ✅ 吻合「容器长度头 = 文件总长」\n"];
    } else {
        [out appendString:@"  ⚠️ 与两种常见的头语义都不吻合\n"];
    }
    [out appendString:@"\n"];

    // ── 3. 逐偏移试解析 ──
    // 从 0 开始、以及跳过 1~4 字节头部后各试一次，找出能解析最远的起点。
    [out appendString:@"── 逐偏移试解析（裸 length-delimited 对）──\n"];
    NSUInteger bestStart = 0;
    NSUInteger bestCount = 0;
    for (NSUInteger start = 0; start <= MIN((NSUInteger)4, len); start++) {
        NSMutableArray<NSData *> *ks = [NSMutableArray array];
        NSMutableArray<NSData *> *vs = [NSMutableArray array];
        NSUInteger fail = 0;
        BOOL ok = ParsePairs(b, len, start, ks, vs, &fail);
        [out appendFormat:@"  起点 %lu：%@（解析出 %lu 对%s）\n",
         (unsigned long)start,
         ok ? @"✅ 完整解析到末尾" : @"❌ 中断",
         (unsigned long)ks.count,
         ok ? @"" : [NSString stringWithFormat:@"，在偏移 %lu 失败", (unsigned long)fail]];
        if (ks.count > bestCount) { bestCount = ks.count; bestStart = start; }
    }
    [out appendString:@"\n"];

    // ── 4. 用最佳起点详细列出前若干对 ──
    [out appendFormat:@"── 按起点 %lu 解读前 12 对 ──\n", (unsigned long)bestStart];
    [out appendString:ProbePairs(data, bestStart, 12)];
    [out appendString:@"\n"];

    // ── 5. 现有解析器结论 ──
    [out appendString:@"── 现有解析器（ParseContainer）──\n"];
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    WCContainerHeader header = {NO, 0, 0};
    NSString *parseError = nil;
    if (ParseContainer(data, ks, vs, &header, &parseError)) {
        [out appendFormat:@"  ✅ 解析成功：%lu 对，%@\n",
         (unsigned long)ks.count,
         header.hasHeader
             ? [NSString stringWithFormat:@"带容器头（值 %llu，占 %lu 字节）",
                (unsigned long long)header.headerValue, (unsigned long)header.headerLength]
             : @"无容器头"];
        [out appendString:@"  前 8 对：\n"];
        for (NSUInteger i = 0; i < MIN(ks.count, (NSUInteger)8); i++) {
            [out appendFormat:@"    [%lu] %@ → %@\n",
             (unsigned long)i, PreviewBytes(ks[i]), PreviewBytes(vs[i])];
        }
    } else {
        [out appendFormat:@"  ❌ 解析失败：%@\n", parseError ?: @"未知"];
    }
    [out appendString:@"\n"];

    return out;
}

+ (NSString *)diagnoseDirectory:(NSString *)dir maxDumpBytes:(NSUInteger)maxDumpBytes {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"诊断目录：%@\n\n", dir];

    NSArray<NSString *> *names = @[WCExptInsertKeyFile, WCExptInsertItemFile];
    for (NSString *name in names) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        [out appendString:[self diagnoseFile:path name:name maxDumpBytes:maxDumpBytes]];
    }

    // 目录里还有哪些文件（可能有我们没考虑到的格式版本）
    [out appendString:@"══════ 目录清单 ══════\n"];
    NSString *listDiag = nil;
    NSArray<WCExptFile *> *files = [WCExptStore filesInDirectory:dir diagnostic:&listDiag];
    if (files.count == 0) {
        [out appendFormat:@"（列不出文件：%@）\n", listDiag ?: @"未知"];
    }
    for (WCExptFile *f in files) {
        [out appendFormat:@"  %-28s %10llu 字节  %@\n",
         f.name.UTF8String, f.size, f.modified ?: @"-"];
    }
    return out;
}

#pragma mark - 写入后验证（关键）

/// 验证某个 key 在两个 map 里的状态，并把它与文件中真实下发的条目逐字段对比。
/// 只读。这是定位「写进去了但微信不认」的核心手段。
+ (NSString *)verifyKey:(NSString *)key inDirectory:(NSString *)dir {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"验证 key：%@\n", key];

    NSString *keyPath = [dir stringByAppendingPathComponent:WCExptInsertKeyFile];
    NSString *itemPath = [dir stringByAppendingPathComponent:WCExptInsertItemFile];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        [out appendString:@"❌ 读取缓存文件失败\n"];
        return out;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCContainerHeader kh = {NO, 0, 0}, ih = {NO, 0, 0};
    NSString *err = nil;
    if (!ParseContainer(keyData, ks, kvs, &kh, &err)) {
        [out appendFormat:@"❌ key 文件解析失败：%@\n", err];
        return out;
    }
    if (!ParseContainer(itemData, iks, ivs, &ih, &err)) {
        [out appendFormat:@"❌ item 文件解析失败：%@\n", err];
        return out;
    }
    [out appendFormat:@"key 文件：%lu 条，%@\n",
     (unsigned long)ks.count,
     kh.hasHeader ? [NSString stringWithFormat:@"头 %llu", (unsigned long long)kh.headerValue] : @"无头"];
    [out appendFormat:@"item 文件：%lu 条，%@\n\n",
     (unsigned long)ivs.count,
     ih.hasHeader ? [NSString stringWithFormat:@"头 %llu", (unsigned long long)ih.headerValue] : @"无头"];

    // ── 1. 找我们的 key ──
    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSInteger keyIndex = -1;
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) { keyIndex = (NSInteger)i; break; }
    }
    if (keyIndex < 0) {
        [out appendString:@"❌ exptappkey.cache 里没有这个 key —— 写入没生效或已被覆盖\n"];
        return out;
    }
    NSData *exptIdBytes = kvs[keyIndex];
    NSString *exptIdStr = [[NSString alloc] initWithData:exptIdBytes encoding:NSUTF8StringEncoding];
    [out appendFormat:@"✅ key 命中（第 %ld 条）→ exptId 字节 %lu 个：%@\n",
     (long)keyIndex, (unsigned long)exptIdBytes.length, PreviewBytes(exptIdBytes)];
    [out appendFormat:@"   exptId 解码为字符串：%@\n", exptIdStr ?: @"(不是合法 UTF-8)"];

    // ── 2. exptId 字节形态对比（真实条目 vs 我们的）──
    [out appendString:@"\n── exptId 字节形态对比 ──\n"];
    NSUInteger sampleCount = 0;
    for (NSUInteger i = 0; i < kvs.count && sampleCount < 5; i++) {
        if ((NSInteger)i == keyIndex) continue;
        [out appendFormat:@"  真实[%lu] %@\n", (unsigned long)i, PreviewBytes(kvs[i])];
        sampleCount++;
    }
    [out appendFormat:@"  我们     %@\n", PreviewBytes(exptIdBytes)];

    // ── 3. 在 item map 里找对应条目 ──
    NSInteger itemIndex = -1;
    for (NSUInteger i = 0; i < iks.count; i++) {
        if ([iks[i] isEqualToData:exptIdBytes]) { itemIndex = (NSInteger)i; break; }
    }
    if (itemIndex < 0) {
        [out appendString:@"\n❌ exptappitem.cache 里没有这个 exptId 的条目 —— 映射断裂！\n"];
        [out appendString:@"   item map 的 key 列表前 5 个：\n"];
        for (NSUInteger i = 0; i < MIN(iks.count, (NSUInteger)5); i++) {
            [out appendFormat:@"    [%lu] %@\n", (unsigned long)i, PreviewBytes(iks[i])];
        }
        return out;
    }
    NSData *ourItem = ivs[itemIndex];
    [out appendFormat:@"\n✅ item 命中（第 %ld 条）\n\n", (long)itemIndex];

    // ── 4. 我们的 item 逐字段 ──
    [out appendString:DescribeItem(ourItem, @"── 我们写入的 item ──")];
    [out appendString:@"\n"];

    // ── 5. 真实条目逐字段（对照）──
    NSUInteger shown = 0;
    for (NSUInteger i = 0; i < ivs.count && shown < 2; i++) {
        if ((NSInteger)i == itemIndex) continue;
        [out appendString:DescribeItem(ivs[i], [NSString stringWithFormat:@"── 真实下发的 item #%lu（对照）──", (unsigned long)i])];
        [out appendString:@"\n"];
        shown++;
    }

    // ── 6. 按微信的判定条件逐项核对 ──
    [out appendString:@"── 按微信判定条件核对 ──\n"];
    const uint8_t *b = (const uint8_t *)ourItem.bytes;
    NSUInteger len = ourItem.length, off = 0;
    uint64_t fExptId = 0, fStart = 0, fEnd = 0, fFromSystem = 0, fUseFlag = 0;
    BOOL hasArgs = NO;
    while (off < len) {
        uint64_t tag = 0;
        if (!ReadVarint(b, len, &off, &tag)) break;
        uint32_t field = (uint32_t)(tag >> 3), wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!ReadVarint(b, len, &off, &v)) break;
            switch (field) {
                case 1: fExptId = v; break;
                case 4: fStart = v; break;
                case 5: fEnd = v; break;
                case 10: fFromSystem = v; break;
                case 13: fUseFlag = v; break;
            }
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!ReadVarint(b, len, &off, &size) || off + (NSUInteger)size > len) break;
            if (field == 6) hasArgs = YES;
            off += (NSUInteger)size;
        } else if (wire == 5) { if (off + 4 > len) break; off += 4; }
        else if (wire == 1) { if (off + 8 > len) break; off += 8; }
        else break;
    }
    uint32_t now = (uint32_t)[[NSDate date] timeIntervalSince1970];
    [out appendFormat:@"  exptId = %llu → %@\n", (unsigned long long)fExptId,
     fExptId != 0 ? @"✅ 非 0（getExptItemByUseFlag 会采用 app item）" : @"❌ 为 0（会被丢弃！）"];
    [out appendFormat:@"  isReady: startTimeSec(%llu) <= now(%u) %@；endTimeSec(%llu) %@\n",
     (unsigned long long)fStart, now, fStart <= now ? @"✅" : @"❌",
     (unsigned long long)fEnd, (fEnd == 0 || fEnd >= now) ? @"✅ 未过期" : @"❌ 已过期"];
    [out appendFormat:@"  exptArgs 存在：%@\n", hasArgs ? @"✅" : @"❌（getAppExpt 会直接返回 nil）"];
    [out appendFormat:@"  fromSystem = %llu → isFromApp = %@（init 默认为 0）\n",
     (unsigned long long)fFromSystem, fFromSystem == 1 ? @"YES" : @"NO"];
    [out appendFormat:@"  useFlag = %llu（init 默认为 0）\n", (unsigned long long)fUseFlag];

    // exptId 字符串 vs item 内 uint32 是否一致
    if (exptIdStr) {
        unsigned long long parsed = strtoull(exptIdStr.UTF8String, NULL, 10);
        [out appendFormat:@"  key map 的 exptId 字符串(%llu) 与 item 内 exptId(%llu)：%@\n",
         parsed, (unsigned long long)fExptId,
         parsed == fExptId ? @"✅ 一致" : @"❌ 不一致（映射会失败）"];
    }

    return out;
}

@end
