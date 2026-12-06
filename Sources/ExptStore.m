//
//  ExptStore.m
//

#import "ExptStore.h"
#import "WCSandbox.h"
#import "PBWire.h"

#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <dirent.h>
#include <string.h>
#include <errno.h>

NSString *const WCExptKeyLiquidGlass = @"clicfg_ios26_redesign_enabled";
NSString *const WCExptKeyDuoSearch   = @"clicfg_ios_websearch_duo_new_style";

static const NSUInteger kMaxFileSize = 64 * 1024 * 1024;
static const NSUInteger kMaxBackups  = 10;

@implementation WCExptFile
@end

@implementation WCExptHit
@end

#pragma mark - 小工具

static NSString *WCHexContext(NSData *data, NSUInteger offset, NSUInteger radius) {
    NSUInteger start = offset > radius ? offset - radius : 0;
    NSUInteger end = MIN(data.length, offset + radius);
    if (end <= start) return @"";
    NSData *slice = [data subdataWithRange:NSMakeRange(start, end - start)];
    NSMutableString *hex = [NSMutableString string];
    const uint8_t *b = (const uint8_t *)slice.bytes;
    for (NSUInteger i = 0; i < slice.length; i++) {
        [hex appendFormat:@"%02x", b[i]];
        if ((i + 1) % 32 == 0) [hex appendString:@"\n"];
        else if ((i + 1) % 4 == 0) [hex appendString:@" "];
    }
    NSString *ascii = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding] ?: @"";
    return [NSString stringWithFormat:@"偏移 %lu 附近 %lu 字节\nHEX:\n%@\n\nASCII:\n%@",
            (unsigned long)offset, (unsigned long)slice.length, hex, ascii];
}

/// 取出 flat 里 node 所在父节点的全部子节点（含 node 自己），用于展示局部结构。
static NSString *WCContextForFlat(NSArray<PBNode *> *flat, PBNode *node) {
    if (!node) return @"";
    NSMutableString *s = [NSMutableString string];
    for (PBNode *n in flat) {
        if (n.parent != node.parent) continue;
        if (n.absOffset + n.length < node.absOffset) continue;
        if (n.absOffset > node.absOffset + 4096) continue;
        NSString *indent = [@"" stringByPaddingToLength:n.depth * 2 withString:@" " startingAtIndex:0];
        if (n.wireType == PBWireTypeBytes && n.text) {
            [s appendFormat:@"%@#%u bytes len=%lu @%lu \"%@\"%@\n", indent, n.number,
             (unsigned long)n.length, (unsigned long)n.absOffset, n.text,
             n.hasChildren ? @"  (嵌套)" : @""];
        } else if (n.wireType == PBWireTypeVarint) {
            [s appendFormat:@"%@#%u varint @%lu = %llu\n", indent, n.number,
             (unsigned long)n.absOffset, (unsigned long long)n.varint];
        } else {
            [s appendFormat:@"%@#%u len=%lu @%lu\n", indent, n.number,
             (unsigned long)n.length, (unsigned long)n.absOffset];
        }
    }
    return s;
}

/// 递归收集目录下的普通文件。
///
/// 旧实现用 -contentsOfDirectoryAtPath:error:nil：错误被吞掉、隐藏文件被跳过、
/// 子目录直接丢弃、fstatat 失败静默 continue —— 所以「扫描」永远只看到一层，
/// 而且分不清「目录为空」和「读不了」。
static void WCGatherFiles(NSString *dir,
                          NSUInteger depth,
                          NSUInteger maxDepth,
                          NSMutableArray<WCExptFile *> *out,
                          NSMutableString *log,
                          NSUInteger *dirs,
                          NSUInteger *links,
                          NSUInteger *errors) {
    DIR *handle = opendir(dir.fileSystemRepresentation);
    if (!handle) {
        (*errors)++;
        [log appendFormat:@"  ⚠️ %@: opendir 失败 errno=%d (%s)\n", dir, errno, strerror(errno)];
        return;
    }
    (*dirs)++;

    struct dirent *entry;
    while ((entry = readdir(handle)) != NULL) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

        struct stat st;
        if (fstatat(dirfd(handle), raw, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            (*errors)++;
            [log appendFormat:@"  ⚠️ %@: stat 失败 errno=%d (%s)\n",
             [dir stringByAppendingPathComponent:[NSString stringWithUTF8String:raw] ?: @""],
             errno, strerror(errno)];
            continue;
        }
        NSString *name = [NSString stringWithUTF8String:raw];
        if (name.length == 0) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        if (S_ISLNK(st.st_mode)) { (*links)++; continue; }
        if (S_ISDIR(st.st_mode)) {
            if (depth + 1 <= maxDepth) {
                WCGatherFiles(full, depth + 1, maxDepth, out, log, dirs, links, errors);
            }
            continue;
        }
        if (!S_ISREG(st.st_mode)) continue;

        WCExptFile *file = [WCExptFile new];
        file.name = name;
        file.path = full;
        file.size = (unsigned long long)st.st_size;
        file.modified = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)st.st_mtimespec.tv_sec];
        [out addObject:file];
        if (depth == 0) {
            [log appendFormat:@"  %@  %llu 字节\n", name, file.size];
        } else {
            [log appendFormat:@"  %@（子目录）\n", full];
        }
    }
    closedir(handle);
}

@implementation WCExptStore

#pragma mark - 目录与文件

+ (NSArray<WCExptFile *> *)filesInDirectory:(NSString *)dir
                                   maxDepth:(NSUInteger)maxDepth
                                 diagnostic:(NSString **)diag {
    NSMutableString *log = [NSMutableString string];
    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    [log appendFormat:@"授权 %@\n  → %@\n", dir, method ?: @"(nil)"];
    if (token < 0) {
        if (diag) *diag = log;
        return @[];
    }

    NSMutableArray<WCExptFile *> *result = [NSMutableArray array];
    NSUInteger dirs = 0, links = 0, errors = 0;
    WCGatherFiles(dir, 0, maxDepth, result, log, &dirs, &links, &errors);
    WCReleaseAccess(token);

    [log appendFormat:@"枚举：目录 %lu 个，文件 %lu 个，符号链接 %lu 个，读取错误 %lu 次\n",
     (unsigned long)dirs, (unsigned long)result.count,
     (unsigned long)links, (unsigned long)errors];

    [result sortUsingComparator:^NSComparisonResult(WCExptFile *a, WCExptFile *b) {
        return [a.path compare:b.path];
    }];
    if (diag) *diag = log;
    return result;
}

+ (NSArray<WCExptFile *> *)filesInDirectory:(NSString *)dir diagnostic:(NSString **)diag {
    return [self filesInDirectory:dir maxDepth:0 diagnostic:diag];
}

+ (NSData *)readFile:(NSString *)path diagnostic:(NSString **)diag {
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *name = path.lastPathComponent;
    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    if (token < 0) {
        if (diag) *diag = method;
        return nil;
    }
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) {
        WCReleaseAccess(token);
        if (diag) *diag = [NSString stringWithFormat:@"打开目录失败 errno=%d", errno];
        return nil;
    }
    NSData *data = nil;
    int fd = openat(dfd, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (diag) *diag = [NSString stringWithFormat:@"打开文件失败 errno=%d", errno];
    } else {
        NSMutableData *buffer = [NSMutableData data];
        char chunk[65536];
        ssize_t n;
        BOOL ok = YES;
        while ((n = read(fd, chunk, sizeof(chunk))) > 0) {
            [buffer appendBytes:chunk length:(NSUInteger)n];
            if (buffer.length > kMaxFileSize) { ok = NO; break; }
        }
        if (n < 0) ok = NO;
        if (ok) data = buffer;
        else if (diag) *diag = @"读取失败或文件过大";
        close(fd);
    }
    close(dfd);
    WCReleaseAccess(token);
    return data;
}

+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString **)diag {
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *name = path.lastPathComponent;
    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    if (token < 0) {
        if (diag) *diag = method;
        return NO;
    }
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) {
        WCReleaseAccess(token);
        if (diag) *diag = [NSString stringWithFormat:@"打开目录失败 errno=%d", errno];
        return NO;
    }
    BOOL ok = NO;
    int fd = openat(dfd, name.fileSystemRepresentation, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (diag) *diag = [NSString stringWithFormat:@"以写方式打开失败 errno=%d", errno];
    } else {
        const uint8_t *p = (const uint8_t *)data.bytes;
        NSUInteger remaining = data.length;
        ok = YES;
        while (remaining > 0) {
            ssize_t w = write(fd, p, remaining);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO;
                break;
            }
            if (w == 0) { ok = NO; break; }
            p += w;
            remaining -= (NSUInteger)w;
        }
        if (ok && fsync(fd) != 0) ok = NO;
        close(fd);
        if (!ok && diag) *diag = @"写入失败";
    }
    close(dfd);
    WCReleaseAccess(token);
    return ok;
}

+ (NSString *)dumpFile:(NSString *)path maxNodes:(NSUInteger)maxNodes diagnostic:(NSString **)diag {
    NSData *data = [self readFile:path diagnostic:diag];
    if (!data.length) return nil;
    NSArray<PBNode *> *flat = PBFlatten(data, 6);
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"文件 %@\n大小 %lu 字节\n解析出 %lu 个字段\n\n",
     path.lastPathComponent, (unsigned long)data.length, (unsigned long)flat.count];
    [out appendString:PBDump(flat, maxNodes)];
    return out;
}

#pragma mark - 扫描

+ (NSArray<WCExptHit *> *)scanKey:(NSString *)key inDirectory:(NSString *)dir diagnostic:(NSString **)diag {
    NSMutableArray<WCExptHit *> *hits = [NSMutableArray array];
    NSMutableString *log = [NSMutableString string];
    NSString *listDiag = nil;
    // 深度 2：正常 mmexpt 是平的，但有的版本/多账号会在里面再分一层。
    NSArray<WCExptFile *> *files = [self filesInDirectory:dir maxDepth:2 diagnostic:&listDiag];
    if (listDiag.length) [log appendString:listDiag];
    if (!files.count) {
        [log appendFormat:@"\n%@ 下没有可读文件：不会把这种情况当成“key 不存在”。\n", dir];
        if (diag) *diag = log;
        return hits;
    }

    for (WCExptFile *file in files) {
        NSString *readDiag = nil;
        NSData *data = [self readFile:file.path diagnostic:&readDiag];
        if (!data.length) {
            [log appendFormat:@"%@: 读取失败（%@）\n", file.name, readDiag ?: @"未知原因"];
            continue;
        }
        NSArray<NSNumber *> *rawOffsets = PBFindOffsets(data, key);
        if (!rawOffsets.count) {
            [log appendFormat:@"%@: 未出现该 key\n", file.name];
            continue;
        }
        NSArray<PBNode *> *flat = PBFlatten(data, 6);
        NSArray<PBNode *> *keyNodes = PBFindNodesByText(flat, key);
        [log appendFormat:@"%@: 原始命中 %lu 处，解析出 %lu 个 key 字段\n",
         file.name, (unsigned long)rawOffsets.count, (unsigned long)keyNodes.count];

        if (!keyNodes.count) {
            // key 确实在字节里，但没被解析成独立字段（结构特殊）。仍然报告出来供人工判断。
            for (NSNumber *offset in rawOffsets) {
                WCExptHit *hit = [WCExptHit new];
                hit.fileName = file.name;
                hit.filePath = file.path;
                hit.key = key;
                hit.keyOffset = offset.unsignedIntegerValue;
                hit.candidateCount = 0;
                hit.context = WCHexContext(data, offset.unsignedIntegerValue, 96);
                [hits addObject:hit];
            }
            continue;
        }

        for (PBNode *keyNode in keyNodes) {
            NSArray<PBNode *> *candidates = PBValueCandidates(flat, keyNode);
            WCExptHit *hit = [WCExptHit new];
            hit.fileName = file.name;
            hit.filePath = file.path;
            hit.key = key;
            hit.keyOffset = keyNode.absOffset;
            hit.candidateCount = candidates.count;
            if (candidates.count) {
                PBNode *value = candidates.firstObject;
                hit.currentValue = value.text;
                hit.valueOffset = value.absOffset;
                hit.valueLength = value.length;
            }
            hit.context = WCContextForFlat(flat, keyNode);
            [hits addObject:hit];
            [log appendFormat:@"  @%lu  当前值 %@（候选 %lu 个）\n",
             (unsigned long)hit.keyOffset, hit.currentValue ?: @"(未识别)", (unsigned long)candidates.count];
        }
    }
    [log appendFormat:@"\n共扫描 %lu 个文件，命中 %lu 个 key 实例。\n",
     (unsigned long)files.count, (unsigned long)hits.count];
    if (diag) *diag = log;
    return hits;
}

#pragma mark - 备份

+ (NSString *)backupRoot {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *root = [docs stringByAppendingPathComponent:@"Backups"];
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return root;
}

+ (NSArray<NSString *> *)listBackups {
    NSArray<NSString *> *names = [NSFileManager.defaultManager
                                  contentsOfDirectoryAtPath:[self backupRoot] error:nil];
    return [names sortedArrayUsingSelector:@selector(compare:)].reverseObjectEnumerator.allObjects;
}

+ (NSString *)backupData:(NSData *)data fileName:(NSString *)fileName diagnostic:(NSMutableString *)log {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *stamp = [formatter stringFromDate:NSDate.date];
    NSString *folder = [[self backupRoot] stringByAppendingPathComponent:stamp];
    NSFileManager *files = NSFileManager.defaultManager;
    [files createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *target = [folder stringByAppendingPathComponent:fileName];
    if (![data writeToFile:target atomically:YES]) {
        [log appendFormat:@"备份写入失败 %@\n", target];
        return nil;
    }
    [log appendFormat:@"已备份到 %@\n", target];

    // 只保留最近 kMaxBackups 份。
    NSArray<NSString *> *all = [files contentsOfDirectoryAtPath:[self backupRoot] error:nil];
    NSArray<NSString *> *sorted = [all sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = 0; i + kMaxBackups < sorted.count; i++) {
        [files removeItemAtPath:[[self backupRoot] stringByAppendingPathComponent:sorted[i]] error:nil];
    }
    return folder;
}

#pragma mark - 改写

+ (BOOL)applyValue:(NSString *)value toHit:(WCExptHit *)hit diagnostic:(NSString **)diag {
    NSMutableString *log = [NSMutableString string];
    if (!hit.valueLength) {
        if (diag) *diag = @"该命中没有识别出可改写的值字段，请先看结构导出再决定";
        return NO;
    }
    NSData *original = [self readFile:hit.filePath diagnostic:nil];
    if (!original.length) {
        if (diag) *diag = @"读取原文件失败";
        return NO;
    }
    NSData *newBytes = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!newBytes.length) {
        if (diag) *diag = @"目标值为空";
        return NO;
    }

    NSData *result = nil;
    if (newBytes.length == hit.valueLength) {
        // 等长：原地改一个字节，不动任何长度前缀，零风险。
        result = PBPatchInPlace(original, hit.valueOffset, newBytes);
        [log appendFormat:@"等长原地改写 @%lu（%lu 字节）：%@ → %@\n",
         (unsigned long)hit.valueOffset, (unsigned long)hit.valueLength,
         hit.currentValue ?: @"?", value];
    } else {
        // 变长：必须整体重编码，且要先通过往返校验。
        NSArray<PBNode *> *flat = PBFlatten(original, 6);
        PBNode *target = nil;
        for (PBNode *n in flat) {
            if (n.absOffset == hit.valueOffset && n.length == hit.valueLength) { target = n; break; }
        }
        if (!target) {
            if (diag) *diag = @"未能在解析树里定位到目标字段，拒绝改写";
            return NO;
        }
        PBSetPayload(flat, target, newBytes);
        result = PBReserialize(flat, original);
        if (!result) {
            if (diag) *diag = @"往返校验未通过：这份文件的结构没有被完整解析出来，"
                               @"为避免写坏实验缓存，已拒绝改写。请先导出结构人工确认。";
            return NO;
        }
        [log appendFormat:@"变长重编码：%lu → %lu 字节\n",
         (unsigned long)original.length, (unsigned long)result.length];
    }
    if (!result) {
        if (diag) *diag = @"生成新内容失败";
        return NO;
    }

    // 写前自检：新内容里必须能在同一位置读到新值。
    NSArray<NSNumber *> *check = PBFindOffsets(result, value);
    if (!check.count) {
        if (diag) *diag = @"自检失败：新内容里找不到目标值，已放弃写入";
        return NO;
    }

    // fileName 现在是文件名本身；如果将来带上子目录，备份时也不能出现 "/"。
    NSString *backupName = [hit.fileName stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *backup = [self backupData:original fileName:backupName diagnostic:log];
    if (!backup) {
        if (diag) *diag = log;
        return NO;
    }

    NSString *writeDiag = nil;
    if (![self writeData:result toPath:hit.filePath diagnostic:&writeDiag]) {
        [log appendFormat:@"写入失败：%@\n", writeDiag ?: @"未知错误"];
        if (diag) *diag = log;
        return NO;
    }

    // 写后回读确认。
    NSData *verify = [self readFile:hit.filePath diagnostic:nil];
    if (![verify isEqualToData:result]) {
        [log appendString:@"回读校验不一致，已自动从备份还原\n"];
        NSString *restoreDiag = nil;
        [self writeData:original toPath:hit.filePath diagnostic:&restoreDiag];
        if (diag) *diag = log;
        return NO;
    }
    [log appendFormat:@"写入并回读校验通过：%@\n", hit.filePath];
    if (diag) *diag = log;
    return YES;
}

+ (BOOL)restoreFromBackup:(NSString *)backupName toDirectory:(NSString *)dir diagnostic:(NSString **)diag {
    NSMutableString *log = [NSMutableString string];
    NSString *folder = [[self backupRoot] stringByAppendingPathComponent:backupName];
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [files contentsOfDirectoryAtPath:folder error:nil];
    if (!names.count) {
        if (diag) *diag = @"该备份为空或不存在";
        return NO;
    }
    BOOL all = YES;
    for (NSString *name in names) {
        NSData *data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
        if (!data) { [log appendFormat:@"%@: 读取备份失败\n", name]; all = NO; continue; }
        NSString *writeDiag = nil;
        NSString *target = [dir stringByAppendingPathComponent:name];
        if ([self writeData:data toPath:target diagnostic:&writeDiag]) {
            [log appendFormat:@"%@: 已还原\n", name];
        } else {
            [log appendFormat:@"%@: 还原失败（%@）\n", name, writeDiag ?: @"未知"];
            all = NO;
        }
    }
    if (diag) *diag = log;
    return all;
}

@end
