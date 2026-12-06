//
//  PBWire.m
//

#import "PBWire.h"

@implementation PBNode
+ (NSString *)wireName:(PBWireType)t {
    switch (t) {
        case PBWireTypeVarint: return @"varint";
        case PBWireTypeFixed64: return @"fixed64";
        case PBWireTypeBytes: return @"bytes";
        case PBWireTypeFixed32: return @"fixed32";
        default: return @"group";
    }
}
- (NSString *)description {
    return [NSString stringWithFormat:@"#%u %@ @%lu+%lu%@",
            self.number, [PBNode wireName:self.wireType],
            (unsigned long)self.absOffset, (unsigned long)self.length,
            self.text ? [NSString stringWithFormat:@" %@", self.text] : @""];
}
@end

#pragma mark - 基础原语

static BOOL PBReadVarint(const uint8_t *b, NSUInteger len, NSUInteger *off, uint64_t *out) {
    uint64_t value = 0;
    int shift = 0;
    while (*off < len) {
        uint8_t byte = b[(*off)++];
        value |= (uint64_t)(byte & 0x7F) << shift;
        if ((byte & 0x80) == 0) {
            *out = value;
            return YES;
        }
        shift += 7;
        if (shift > 63) return NO;
    }
    return NO;
}

/// payload 是否为「可打印 UTF-8」。用来区分字符串与二进制/嵌套消息。
static NSString *PBPrintableUTF8(NSData *data) {
    if (!data.length || data.length > 4096) return nil;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s.length) return nil;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < 0x20 && c != '\t' && c != '\n' && c != '\r') return nil;
        if (c == 0x7F) return nil;
    }
    return s;
}

#pragma mark - 解析

static BOOL PBParse(NSData *data, NSUInteger base, NSInteger parent, NSUInteger depth,
                    NSUInteger maxDepth, NSMutableArray<PBNode *> *out) {
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger off = 0;
    NSUInteger startCount = out.count;

    while (off < len) {
        uint64_t key;
        if (!PBReadVarint(b, len, &off, &key)) return NO;
        uint32_t number = (uint32_t)(key >> 3);
        PBWireType wt = (PBWireType)(key & 0x7);
        if (number == 0) return NO;

        PBNode *node = [PBNode new];
        node.parent = parent;
        node.depth = depth;
        node.number = number;
        node.wireType = wt;

        switch (wt) {
            case PBWireTypeVarint: {
                NSUInteger valueStart = off;
                uint64_t v;
                if (!PBReadVarint(b, len, &off, &v)) return NO;
                node.absOffset = base + valueStart;
                node.length = off - valueStart;
                node.payload = [data subdataWithRange:NSMakeRange(valueStart, off - valueStart)];
                node.varint = v;
                break;
            }
            case PBWireTypeFixed64: {
                if (off + 8 > len) return NO;
                node.absOffset = base + off;
                node.length = 8;
                node.payload = [data subdataWithRange:NSMakeRange(off, 8)];
                off += 8;
                break;
            }
            case PBWireTypeFixed32: {
                if (off + 4 > len) return NO;
                node.absOffset = base + off;
                node.length = 4;
                node.payload = [data subdataWithRange:NSMakeRange(off, 4)];
                off += 4;
                break;
            }
            case PBWireTypeBytes: {
                uint64_t l;
                if (!PBReadVarint(b, len, &off, &l)) return NO;
                if (l > len || off + l > len) return NO;
                node.absOffset = base + off;
                node.length = (NSUInteger)l;
                node.payload = [data subdataWithRange:NSMakeRange(off, (NSUInteger)l)];
                node.text = PBPrintableUTF8(node.payload);
                off += (NSUInteger)l;
                break;
            }
            default:
                return NO; // group 在微信这些文件里不出现，遇到就视为解析失败
        }

        [out addObject:node];
        NSInteger myIndex = (NSInteger)out.count - 1;

        // 递归尝试把 bytes payload 当作嵌套消息。失败则回滚，保持展平数组干净。
        if (wt == PBWireTypeBytes && depth < maxDepth && node.length > 1) {
            NSUInteger mark = out.count;
            if (PBParse(node.payload, node.absOffset, myIndex, depth + 1, maxDepth, out)) {
                node.hasChildren = YES;
            } else {
                [out removeObjectsInRange:NSMakeRange(mark, out.count - mark)];
            }
        }
    }
    return out.count > startCount;
}

NSArray<PBNode *> *PBFlatten(NSData *data, NSUInteger maxDepth) {
    NSMutableArray<PBNode *> *out = [NSMutableArray array];
    if (data.length) PBParse(data, 0, -1, 0, maxDepth, out);
    return out;
}

#pragma mark - 查找

NSArray<NSNumber *> *PBFindOffsets(NSData *data, NSString *needle) {
    NSMutableArray<NSNumber *> *result = [NSMutableArray array];
    NSData *pattern = [needle dataUsingEncoding:NSUTF8StringEncoding];
    if (!pattern.length || data.length < pattern.length) return result;
    const uint8_t *hay = (const uint8_t *)data.bytes;
    const uint8_t *pat = (const uint8_t *)pattern.bytes;
    NSUInteger n = data.length, m = pattern.length;
    for (NSUInteger i = 0; i + m <= n; i++) {
        if (memcmp(hay + i, pat, m) == 0) [result addObject:@(i)];
    }
    return result;
}

NSArray<PBNode *> *PBFindNodesByText(NSArray<PBNode *> *flat, NSString *needle) {
    NSMutableArray<PBNode *> *result = [NSMutableArray array];
    for (PBNode *n in flat) {
        if (n.text && [n.text isEqualToString:needle]) [result addObject:n];
    }
    return result;
}

static BOOL PBLooksLikeValue(NSString *s) {
    if (!s.length || s.length > 32) return NO;
    static NSSet<NSString *> *literals;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        literals = [NSSet setWithArray:@[@"0", @"1", @"true", @"false", @"yes", @"no", @"on", @"off"]];
    });
    if ([literals containsObject:s.lowercaseString]) return YES;
    // 纯数字（含负号/小数点）
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789.-+"];
    NSCharacterSet *bad = [allowed invertedSet];
    return [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}

NSArray<PBNode *> *PBValueCandidates(NSArray<PBNode *> *flat, PBNode *keyNode) {
    NSMutableArray<PBNode *> *result = [NSMutableArray array];
    if (!keyNode) return result;
    NSUInteger keyIndex = [flat indexOfObject:keyNode];
    if (keyIndex == NSNotFound) return result;
    for (NSUInteger i = keyIndex + 1; i < flat.count; i++) {
        PBNode *n = flat[i];
        if (n.parent != keyNode.parent) continue;
        if (n.wireType != PBWireTypeBytes) continue;
        if (!n.text || !PBLooksLikeValue(n.text)) continue;
        [result addObject:n];
    }
    return result;
}

#pragma mark - 改写

NSData *PBPatchInPlace(NSData *raw, NSUInteger absOffset, NSData *replacement) {
    if (!replacement.length) return nil;
    if (absOffset + replacement.length > raw.length) return nil;
    NSMutableData *out = [raw mutableCopy];
    [out replaceBytesInRange:NSMakeRange(absOffset, replacement.length) withBytes:replacement.bytes];
    return out;
}

#pragma mark - 重新序列化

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

void PBSetPayload(NSArray<PBNode *> *flat, PBNode *node, NSData *newPayload) {
    if (!node || !newPayload) return;
    node.payload = newPayload;
    node.length = newPayload.length;
    node.text = PBPrintableUTF8(newPayload);
    node.suppressChildren = YES;
    node.hasChildren = NO;
}

/// 按 parent 关系重建子节点索引表。展平数组是深度优先的，父节点一定在子节点之前。
static NSDictionary<NSNumber *, NSArray<NSNumber *> *> *PBChildIndex(NSArray<PBNode *> *flat) {
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *map = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < flat.count; i++) {
        PBNode *n = flat[i];
        if (n.suppressChildren) continue;
        NSNumber *key = @(n.parent);
        NSMutableArray *list = map[key];
        if (!list) {
            list = [NSMutableArray array];
            map[key] = list;
        }
        [list addObject:@(i)];
    }
    return map;
}

static void PBEmit(NSInteger parent, NSArray<PBNode *> *flat,
                   NSDictionary<NSNumber *, NSArray<NSNumber *> *> *children,
                   NSMutableData *out) {
    NSArray<NSNumber *> *kids = children[@(parent)];
    for (NSNumber *index in kids) {
        PBNode *n = flat[index.unsignedIntegerValue];
        uint64_t key = ((uint64_t)n.number << 3) | (uint64_t)n.wireType;
        PBAppendVarint(out, key);
        if (n.wireType == PBWireTypeBytes) {
            NSData *content = n.payload;
            if (!n.suppressChildren) {
                NSArray<NSNumber *> *sub = children[index];
                if (sub.count) {
                    NSMutableData *nested = [NSMutableData data];
                    PBEmit(index.integerValue, flat, children, nested);
                    content = nested;
                }
            }
            PBAppendVarint(out, content.length);
            [out appendData:content];
        } else {
            [out appendData:n.payload];
        }
    }
}

NSData *PBReserialize(NSArray<PBNode *> *flat, NSData *original) {
    if (!flat.count) return nil;
    NSDictionary<NSNumber *, NSArray<NSNumber *> *> *children = PBChildIndex(flat);

    // 往返校验：未改动的树必须能逐字节还原，否则说明解析不完整，拒绝改写。
    NSMutableData *probe = [NSMutableData data];
    PBEmit(-1, flat, children, probe);
    if (![probe isEqualToData:original]) return nil;

    NSMutableData *out = [NSMutableData data];
    PBEmit(-1, flat, children, out);
    return out;
}

#pragma mark - 导出

NSString *PBDump(NSArray<PBNode *> *flat, NSUInteger maxNodes) {
    NSMutableString *s = [NSMutableString string];
    NSUInteger shown = 0;
    for (PBNode *n in flat) {
        if (shown >= maxNodes) {
            [s appendFormat:@"... 另有 %lu 个字段未显示\n", (unsigned long)(flat.count - shown)];
            break;
        }
        shown++;
        NSString *indent = [@"" stringByPaddingToLength:n.depth * 2 withString:@" " startingAtIndex:0];
        NSString *wire = [PBNode wireName:n.wireType];
        if (n.wireType == PBWireTypeBytes && n.text) {
            [s appendFormat:@"%@#%u %@ len=%lu @%lu  \"%@\"%@\n",
             indent, n.number, wire, (unsigned long)n.length, (unsigned long)n.absOffset,
             n.text, n.hasChildren ? @"  (嵌套)" : @""];
        } else if (n.wireType == PBWireTypeVarint) {
            [s appendFormat:@"%@#%u %@ @%lu  = %llu\n",
             indent, n.number, wire, (unsigned long)n.absOffset, (unsigned long long)n.varint];
        } else {
            [s appendFormat:@"%@#%u %@ len=%lu @%lu%@\n",
             indent, n.number, wire, (unsigned long)n.length, (unsigned long)n.absOffset,
             n.hasChildren ? @"  (嵌套)" : @""];
        }
    }
    return s;
}
