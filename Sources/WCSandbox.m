//
//  WCSandbox.m
//

#import "WCSandbox.h"
#import "worse_query.h"

#include <dlfcn.h>
#include <xpc/xpc.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/fsgetpath.h>
#include <dirent.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <objc/message.h>
#include <objc/runtime.h>

static NSString *const kDefaultGroup = @"group.com.example.weglass";
static NSString *const kWeChatBundleID = @"com.tencent.xin";
static NSString *const kContainerMetadataName = @".com.apple.mobile_container_manager.metadata.plist";

#pragma mark - Entitlements

static id WCCopyEntitlement(NSString *key) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!security) return nil;
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFTypeRef (*copy_fn)(void *, CFStringRef, CFErrorRef *);
    create_fn createTask = (create_fn)dlsym(security, "SecTaskCreateFromSelf");
    copy_fn copyValue = (copy_fn)dlsym(security, "SecTaskCopyValueForEntitlement");
    id value = nil;
    if (createTask && copyValue) {
        void *task = createTask(kCFAllocatorDefault);
        if (task) {
            CFTypeRef raw = copyValue(task, (__bridge CFStringRef)key, NULL);
            value = CFBridgingRelease(raw);
            CFRelease(task);
        }
    }
    dlclose(security);
    return value;
}

NSArray<NSString *> *WCEntitledAppGroups(void) {
    id value = WCCopyEntitlement(@"com.apple.security.application-groups");
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    if ([value isKindOfClass:NSString.class]) [groups addObject:value];
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) {
            if ([item isKindOfClass:NSString.class]) [groups addObject:item];
        }
    }
    return groups;
}

NSString *WCResolvedAppGroup(void) {
    static NSString *resolved;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *ordered = [NSMutableArray array];
        NSArray<NSString *> *entitled = WCEntitledAppGroups();
        // 优先本工程自己的组（签名工具可能改名），其次任意可用组。
        for (NSString *g in entitled) {
            if ([g rangeOfString:@"weglass" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [ordered addObject:g];
            }
        }
        for (NSString *g in entitled) {
            if (![ordered containsObject:g]) [ordered addObject:g];
        }
        if (![ordered containsObject:kDefaultGroup]) [ordered addObject:kDefaultGroup];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *g in ordered) {
            if ([files containerURLForSecurityApplicationGroupIdentifier:g]) {
                resolved = g;
                break;
            }
        }
    });
    return resolved;
}

#pragma mark - Grant

static NSString *WCDescribe(int64_t code) {
    switch (code) {
        case -1: return @"consume failed";
        case -2: return @"API missing";
        case -3: return @"query create failed";
        case -4: return @"symlink failed";
        case -5: return @"query rejected";
        case -6: return @"no token";
        case -8: return @"token does not open target";
        case -255: return @"target missing";
        default: return [NSString stringWithFormat:@"%lld", code];
    }
}

int64_t WCGrantAccess(NSString *path, NSString **method) {
    NSString *group = WCResolvedAppGroup();
    if (!group) {
        if (method) *method = @"no-app-group";
        return -1;
    }
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 && errno == ENOENT) {
        if (method) *method = WCDescribe(-255);
        return -1;
    }

    NSMutableArray<NSString *> *attempts = [NSMutableArray array];
    for (int pass = 0; pass < 2; ++pass) {
        BOOL alt = (pass == 1);
        int64_t handle = worse_query(path, group, alt, false);
        if (handle >= 0) {
            // 只有沙盒拒绝（EPERM）才说明 token 没生效；EACCES 是普通文件权限。
            int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
            if (fd >= 0) {
                close(fd);
                if (method) *method = alt ? @"alt flags" : @"std flags";
                return handle;
            }
            if (errno == EPERM) {
                worse_query_release(handle);
                handle = -8;
            } else {
                if (method) *method = alt ? @"alt flags" : @"std flags";
                return handle;
            }
        }
        [attempts addObject:[NSString stringWithFormat:@"%@: %@", alt ? @"alt" : @"std", WCDescribe(handle)]];
        if (handle == -2) break; // 系统不支持，换 flag 也没用
    }
    if (method) *method = [attempts componentsJoinedByString:@"; "];
    return -1;
}

void WCReleaseAccess(int64_t handle) {
    worse_query_release(handle);
}

#pragma mark - 容器路径工具

static BOOL WCHasHexShape(NSString *text) {
    if (text.length == 0) return NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        BOOL hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!hex) return NO;
    }
    return YES;
}

/// 本 App 自己数据容器的 UUID。
/// inode 反查会命中「自己容器里缓存下来的微信图标」这类路径
/// （…/Library/Application Support/TimeVault/AppIcons/com.tencent.xin.png），
/// 只按字符串包含 com.tencent.xin 判断就会把本 App 的容器当成微信容器。
static NSString *WCOwnContainerUUID(void) {
    static NSString *uuid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *parts = [NSHomeDirectory() componentsSeparatedByString:@"/"];
        NSUInteger index = [parts indexOfObject:@"Application"];
        if (index != NSNotFound && index + 1 < parts.count) {
            NSString *candidate = parts[index + 1];
            if ([[NSUUID alloc] initWithUUIDString:candidate]) uuid = candidate;
        }
    });
    return uuid;
}

/// 从容器内的任意路径反推容器根。
/// 支持 /private/var/mobile/Containers/Data/Application/<UUID>/…
/// 与   /private/var/containers/Data/Application/<UUID>/…
/// relative 输出容器内相对路径。
static NSString *WCContainerRootForPath(NSString *path, NSString **relative) {
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    NSUInteger index = [parts indexOfObject:@"Application"];
    if (index == NSNotFound || index + 1 >= parts.count) return nil;
    NSString *uuid = parts[index + 1];
    if (![[NSUUID alloc] initWithUUIDString:uuid]) return nil;

    NSString *root = [[parts subarrayWithRange:NSMakeRange(0, index + 2)] componentsJoinedByString:@"/"];
    if ([root hasPrefix:@"/var/"]) root = [@"/private" stringByAppendingString:root];

    if (relative) {
        NSRange rest = NSMakeRange(index + 2, parts.count - (index + 2));
        *relative = rest.length ? [[parts subarrayWithRange:rest] componentsJoinedByString:@"/"] : @"";
    }
    return root;
}

/// 容器内相对路径的「微信特征强度」。0 表示不是微信特征路径。
/// 只认精确形状，绝不因为文件名里带 com.tencent.xin 就算命中。
static NSInteger WCSignatureRank(NSString *relative) {
    if (relative.length == 0) return 0;
    NSArray<NSString *> *parts = [relative componentsSeparatedByString:@"/"];
    if (parts.count == 0) return 0;

    for (NSString *part in parts) {
        if ([part isEqualToString:@"mmexpt"]) return 3;
    }
    if (parts.count >= 3 &&
        [parts[0] isEqualToString:@"Library"] &&
        [parts[1] isEqualToString:@"Preferences"] &&
        [parts[2] isEqualToString:@"com.tencent.xin.plist"]) return 3;
    if (parts.count >= 2 &&
        [parts[0] isEqualToString:@"Documents"] &&
        [parts[1] isEqualToString:@"MMappedKV"]) return 2;
    if (parts.count >= 3 &&
        [parts[0] isEqualToString:@"Library"] &&
        [parts[1] isEqualToString:@"Caches"] &&
        parts[2].length == 32 && WCHasHexShape(parts[2])) return 1;
    return 0;
}

static BOOL WCIsDirectory(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    return S_ISDIR(st.st_mode);
}

/// 列目录（只取名字，不递归）。失败返回 nil，outErrno 带 errno。
static NSArray<NSString *> *WCListDirectory(NSString *dir, int *outErrno) {
    DIR *handle = opendir(dir.fileSystemRepresentation);
    if (!handle) {
        if (outErrno) *outErrno = errno;
        return nil;
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(handle)) != NULL) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (name.length) [names addObject:name];
    }
    closedir(handle);
    return names;
}

#pragma mark - 微信容器定位

typedef void *(*q_create_fn)(void);
typedef void (*q_set_class_fn)(void *, uint64_t);
typedef void (*q_set_identifiers_fn)(void *, xpc_object_t);
typedef void (*q_set_flags_fn)(void *, uint64_t);
typedef void *(*q_get_one_fn)(void *);
typedef const char *(*q_obj_path_fn)(void *);
typedef void (*q_free_fn)(void *);

/// 读容器元数据里的 MCMMetadataIdentifier。
/// 这是 containermanagerd 写进容器根的系统身份，比按路径猜可靠得多。
/// 读之前必须先对容器拿到沙盒扩展；读不到返回 nil。
static NSString *WCContainerIdentifier(NSString *container, NSString **note) {
    NSString *metadata = [container stringByAppendingPathComponent:kContainerMetadataName];
    int64_t token = WCGrantAccess(container, NULL);
    if (token < 0) {
        if (note) *note = @"容器授权失败，读不到元数据";
        return nil;
    }
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:metadata options:0 error:&error];
    WCReleaseAccess(token);
    if (data.length == 0) {
        if (note) *note = [NSString stringWithFormat:@"元数据读取失败：%@", error.localizedDescription ?: @"未知"];
        return nil;
    }
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                        options:NSPropertyListImmutable
                                                         format:NULL
                                                          error:NULL];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (note) *note = @"元数据不是字典";
        return nil;
    }
    id value = ((NSDictionary *)plist)[@"MCMMetadataIdentifier"];
    if (![value isKindOfClass:NSString.class]) {
        if (note) *note = @"元数据缺少 MCMMetadataIdentifier";
        return nil;
    }
    return value;
}

/// 元数据读不到时的结构校验。
/// 不是微信的容器不可能同时具备 com.tencent.xin.plist 和 Documents/MMappedKV，
/// 所以这两项同时成立就足以确认身份。
static BOOL WCContainerLooksLikeWeChat(NSString *container) {
    int64_t token = WCGrantAccess(container, NULL);
    if (token < 0) return NO;
    NSFileManager *files = NSFileManager.defaultManager;
    BOOL preferences = [files fileExistsAtPath:
                        [container stringByAppendingPathComponent:@"Library/Preferences/com.tencent.xin.plist"]];
    BOOL mmapped = [files fileExistsAtPath:
                    [container stringByAppendingPathComponent:@"Documents/MMappedKV"]];
    WCReleaseAccess(token);
    return preferences && mmapped;
}

/// 用 fsgetpath 做 inode 反查，找微信数据容器。
///
/// 和旧实现的关键差别：
///  1. 不再「命中第一个含 com.tencent.xin 的路径就返回」。旧逻辑会命中
///     本 App 自己缓存的微信图标，然后把本 App 的容器当成微信容器去遍历。
///  2. 排除本 App 自己的容器 UUID。
///  3. 收集多个候选，逐个用包含器元数据校验身份；确认不了才退回特征排序。
static NSString *WCInodeScanWeChatContainer(NSMutableString *log) {
    struct statfs volume;
    if (statfs(NSHomeDirectory().fileSystemRepresentation, &volume) != 0) {
        [log appendString:@"inode 扫描：statfs 失败\n"];
        return nil;
    }

    // 新建一个临时文件拿到当前 inode 高水位。
    uint64_t top = 0;
    NSString *probe = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probe.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0) top = st.st_ino;
        close(fd);
        unlink(probe.fileSystemRepresentation);
    }
    const uint64_t margin = 1048576, fallbackTop = 40000000;
    uint64_t start = top ? top + margin : fallbackTop;

    char path[PATH_MAX];
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    uint64_t scanned = 0, signatureHits = 0, rejected = 0;

    NSString *own = WCOwnContainerUUID();
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *ranks = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *verified = nil;

    for (uint64_t inode = start; inode >= 16; --inode) {
        if ((inode & 2047) == 0 &&
            NSProcessInfo.processInfo.systemUptime - began > 30.0) {
            [log appendFormat:@"inode 扫描：30s 超时，已扫 %llu 个 inode\n", scanned];
            break;
        }
        scanned++;
        if (fsgetpath(path, sizeof(path), &volume.f_fsid, inode) <= 0) continue;
        if (!strstr(path, "Containers/Data/Application/")) continue;
        if (!strstr(path, "com.tencent.xin")) continue;

        NSString *full = [NSString stringWithUTF8String:path];
        if (full.length == 0) continue;
        if ([full hasPrefix:@"/var/"]) full = [@"/private" stringByAppendingString:full];

        NSString *relative = nil;
        NSString *container = WCContainerRootForPath(full, &relative);
        if (!container) continue;

        if (own.length && [container.lastPathComponent isEqualToString:own]) {
            rejected++;
            continue;
        }

        NSInteger rank = WCSignatureRank(relative);
        if (rank <= 0) {
            rejected++;
            [log appendFormat:@"inode %llu → %@（跳过：不是微信特征路径）\n", inode, full];
            continue;
        }
        signatureHits++;

        if ([seen containsObject:container]) continue;
        [seen addObject:container];

        [log appendFormat:@"inode %llu → %@\n  候选容器：%@（特征强度 %ld）\n",
         inode, full, container, (long)rank];

        NSString *note = nil;
        NSString *identifier = WCContainerIdentifier(container, &note);
        if (identifier.length) {
            [log appendFormat:@"  MCMMetadataIdentifier = %@\n", identifier];
        } else if (note.length) {
            [log appendFormat:@"  %@\n", note];
        }

        if ([identifier isEqualToString:kWeChatBundleID]) {
            verified = container;
            break;
        }
        if (identifier.length) {
            // 有身份但不是微信：直接排除，不再作为候选。
            rejected++;
            [log appendString:@"  身份不是 com.tencent.xin，排除。\n"];
            continue;
        }
        if (WCContainerLooksLikeWeChat(container)) {
            [log appendString:@"  元数据读不到，但结构校验通过（Preferences + MMappedKV）\n"];
            verified = container;
            break;
        }

        [candidates addObject:container];
        ranks[container] = @(rank);
        if (candidates.count >= 16) {
            [log appendString:@"  候选已达 16 个，停止继续收集\n"];
            break;
        }
    }

    NSString *found = verified;
    if (!found && candidates.count) {
        NSArray<NSString *> *sorted = [candidates sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            NSInteger rankA = ranks[a].integerValue;
            NSInteger rankB = ranks[b].integerValue;
            if (rankA != rankB) return rankA > rankB ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b];
        }];
        found = sorted.firstObject;
        [log appendFormat:@"没有容器通过元数据校验，退回特征最强的候选：%@\n", found];
    }

    [log appendFormat:@"inode 扫描：从 %llu 向下扫 %llu 个 inode，特征命中 %llu 个，排除 %llu 个，用时 %.2fs%@\n",
     start, scanned, signatureHits, rejected,
     NSProcessInfo.processInfo.systemUptime - began,
     found ? @"" : @"（未找到）"];
    return found;
}

NSString *WCWeChatDataContainer(NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];

    // 方法 1：LaunchServices 的 LSApplicationProxy。按 bundle id 查，最权威。
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    Class proxy = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxy && [proxy respondsToSelector:proxySel]) {
        id appProxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxy, proxySel, kWeChatBundleID);
        if (appProxy) {
            for (NSString *key in @[@"dataContainerURL", @"containerURL", @"bundleURL"]) {
                SEL getter = NSSelectorFromString(key);
                if (![appProxy respondsToSelector:getter]) {
                    [log appendFormat:@"LSApplicationProxy 无 %@ 属性\n", key];
                    continue;
                }
                id value = ((id (*)(id, SEL))objc_msgSend)(appProxy, getter);
                NSString *path = [value isKindOfClass:NSURL.class] ? ((NSURL *)value).path : nil;
                [log appendFormat:@"LSApplicationProxy.%@ = %@\n", key, path ?: @"(nil)"];
                if (path.length == 0) continue;
                if (![path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"]) continue;

                NSString *identifier = WCContainerIdentifier(path, NULL);
                [log appendFormat:@"  校验 MCMMetadataIdentifier = %@\n", identifier ?: @"(nil)"];
                if (identifier.length == 0 || [identifier isEqualToString:kWeChatBundleID]) {
                    if (diagnostic) *diagnostic = log;
                    return path;
                }
                [log appendString:@"  该容器身份不是微信，忽略。\n"];
            }
        } else {
            [log appendString:@"LSApplicationProxy 返回 nil —— 微信可能没有安装\n"];
        }
    } else {
        [log appendString:@"LSApplicationProxy 不可用\n"];
    }

    // 方法 2：container_query 逐个 class 探测（兜底）。
    void *mgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!mgr) {
        [log appendString:@"dlopen libsystem_containermanager 失败\n"];
    } else {
        q_create_fn create = (q_create_fn)dlsym(mgr, "container_query_create");
        q_set_class_fn setClass = (q_set_class_fn)dlsym(mgr, "container_query_set_class");
        q_set_identifiers_fn setIdentifiers = (q_set_identifiers_fn)dlsym(mgr, "container_query_set_identifiers");
        q_set_flags_fn setFlags = (q_set_flags_fn)dlsym(mgr, "container_query_operation_set_flags");
        q_get_one_fn getOne = (q_get_one_fn)dlsym(mgr, "container_query_get_single_result");
        q_obj_path_fn getPath = (q_obj_path_fn)dlsym(mgr, "container_object_get_path");
        q_free_fn freeQuery = (q_free_fn)dlsym(mgr, "container_query_free");
        if (!create || !setClass || !setIdentifiers || !setFlags || !getOne || !getPath || !freeQuery) {
            [log appendString:@"container_query 符号缺失\n"];
        } else {
            NSString *found = nil;
            for (uint64_t cls = 0; cls <= 32 && !found; ++cls) {
                void *query = create();
                if (!query) continue;
                setClass(query, cls);
                setIdentifiers(query, xpc_string_create(kWeChatBundleID.UTF8String));
                setFlags(query, 0x100000000ULL); // metadata only，绝不创建
                void *object = getOne(query);
                const char *raw = object ? getPath(object) : NULL;
                NSString *path = raw ? [NSString stringWithUTF8String:raw] : nil;
                freeQuery(query);
                if (path.length == 0) continue;
                if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
                [log appendFormat:@"container_query class %llu → %@\n", cls, path];
                if (![path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"] &&
                    ![path hasPrefix:@"/private/var/containers/Data/Application/"]) continue;
                if ([WCContainerIdentifier(path, NULL) isEqualToString:kWeChatBundleID]) found = path;
            }
            if (found) {
                dlclose(mgr);
                if (diagnostic) *diagnostic = log;
                return found;
            }
            [log appendString:@"container_query 未命中，改用 inode 反查\n"];
        }
        dlclose(mgr);
    }

    // 方法 3：inode 反查。
    NSString *scanned = WCInodeScanWeChatContainer(log);
    if (diagnostic) *diagnostic = log;
    return scanned;
}

#pragma mark - 第一阶段：已知布局探测

/// 微信 8.0.81（由反汇编确认）：
///   <容器>/Library/Caches/<MD5(用户名)>/mmexpt/
/// 这里直接按布局探测，不遍历整棵树：
/// 对每个已知父目录，先看它自己下面有没有 mmexpt，再看它的每个子目录下有没有。
/// 复杂度是「父目录的子目录数」，不是「整棵树」。
static void WCProbeKnownLayouts(NSString *container,
                                NSMutableArray<NSString *> *found,
                                NSMutableString *log) {
    NSArray<NSString *> *bases = @[
        @"Library/Caches",
        @"Library/Application Support",
        @"Library/Preferences",
        @"Documents",
        @"tmp",
    ];
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithArray:found];
    NSUInteger probedBases = 0, probedChildren = 0;

    for (NSString *base in bases) {
        NSString *dir = [container stringByAppendingPathComponent:base];
        if (!WCIsDirectory(dir)) {
            [log appendFormat:@"  %@: 不存在\n", base];
            continue;
        }
        probedBases++;

        NSString *direct = [dir stringByAppendingPathComponent:@"mmexpt"];
        if (WCIsDirectory(direct) && ![seen containsObject:direct]) {
            [seen addObject:direct];
            [found addObject:direct];
            [log appendFormat:@"  ★ %@\n", direct];
        }

        int error = 0;
        NSArray<NSString *> *children = WCListDirectory(dir, &error);
        if (!children) {
            [log appendFormat:@"  %@: 无法列出（errno=%d %s）\n", base, error, strerror(error)];
            continue;
        }
        for (NSString *child in children) {
            NSString *childPath = [dir stringByAppendingPathComponent:child];
            if (!WCIsDirectory(childPath)) continue;
            probedChildren++;
            NSString *nested = [childPath stringByAppendingPathComponent:@"mmexpt"];
            if (WCIsDirectory(nested) && ![seen containsObject:nested]) {
                [seen addObject:nested];
                [found addObject:nested];
                [log appendFormat:@"  ★ %@\n", nested];
            }
        }
    }
    [log appendFormat:@"  探测 %lu 个已知父目录、%lu 个子目录，命中 %lu 个 mmexpt\n",
     (unsigned long)probedBases, (unsigned long)probedChildren, (unsigned long)found.count];
}

#pragma mark - 第二阶段：全树遍历

static const NSUInteger kTreeLineLimit = 400;
static const NSInteger kMaxScanDepth = 128;

static BOOL WCNameHasExpt(NSString *name) {
    return [name rangeOfString:@"expt" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 根层优先走微信更可能放数据的分支，避免预算先被 Documents 里的媒体吃掉。
static NSInteger WCRootPriority(NSString *name) {
    if ([name isEqualToString:@"Library"]) return 0;
    if ([name isEqualToString:@"Documents"]) return 1;
    if ([name isEqualToString:@"tmp"]) return 2;
    if ([name hasPrefix:@"."]) return 9;
    return 5;
}

@interface WCTreeScan : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *exptDirs;
@property (nonatomic, strong) NSMutableArray<NSString *> *exptish;
@property (nonatomic, strong) NSMutableString *tree;
@property (nonatomic, assign) NSUInteger treeLines;
@property (nonatomic, assign) unsigned long long visited;
@property (nonatomic, assign) unsigned long long dirs;
@property (nonatomic, assign) unsigned long long openFailed;
@property (nonatomic, assign) unsigned long long depthLimited;
@property (nonatomic, assign) unsigned long long symlinksSkipped;
@property (nonatomic, assign) unsigned long long entriesNotDescended;
@property (nonatomic, assign) NSUInteger maxEntries;
@property (nonatomic, assign) NSUInteger maxDirectories;
@property (nonatomic, assign) NSTimeInterval deadline;
@property (nonatomic, assign) BOOL timedOut;
@property (nonatomic, assign) BOOL budgetHit;
@property (nonatomic, assign) NSUInteger pendingDirectories;
@property (nonatomic, copy) NSString *stopDirectory;
@property (nonatomic, strong) NSMutableArray<NSString *> *incomplete;
@end

@implementation WCTreeScan

- (instancetype)init {
    self = [super init];
    if (self) {
        _exptDirs = [NSMutableArray array];
        _exptish = [NSMutableArray array];
        _tree = [NSMutableString string];
        _incomplete = [NSMutableArray array];
    }
    return self;
}

- (NSString *)indentForDepth:(NSUInteger)depth {
    return [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
}

- (void)noteIncomplete:(NSString *)path reason:(NSString *)reason {
    self.entriesNotDescended++;
    if (self.incomplete.count < 60) {
        [self.incomplete addObject:[NSString stringWithFormat:@"%@ —— %@", path, reason]];
    }
}

- (void)scanRoot:(NSString *)root {
    NSMutableArray<NSArray *> *stack = [NSMutableArray array];
    [stack addObject:@[root, @0]];
    while (stack.count > 0) {
        if (self.timedOut || self.budgetHit) break;
        NSArray *item = stack.lastObject;
        [stack removeLastObject];
        [self scanDirectory:item[0] depth:[item[1] unsignedIntegerValue] stack:stack];
    }
    self.pendingDirectories = stack.count;
}

- (void)scanDirectory:(NSString *)dir
                depth:(NSUInteger)depth
                stack:(NSMutableArray<NSArray *> *)stack {
    if (self.timedOut || self.budgetHit) return;

    if (depth > (NSUInteger)kMaxScanDepth) {
        self.depthLimited++;
        [self noteIncomplete:dir reason:@"超过深度上限"];
        return;
    }
    if (self.dirs >= self.maxDirectories) {
        self.budgetHit = YES;
        self.stopDirectory = dir;
        return;
    }
    if (NSProcessInfo.processInfo.systemUptime > self.deadline) {
        self.timedOut = YES;
        self.stopDirectory = dir;
        return;
    }

    DIR *handle = opendir(dir.fileSystemRepresentation);
    if (!handle) {
        self.openFailed++;
        [self noteIncomplete:dir reason:[NSString stringWithFormat:@"opendir 失败 errno=%d", errno]];
        if (depth <= 1) {
            [self.tree appendFormat:@"%@⚠️ opendir 失败 errno=%d (%s)\n",
             [self indentForDepth:depth], errno, strerror(errno)];
        }
        return;
    }
    self.dirs++;

    NSMutableArray<NSArray *> *childDirs = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(handle)) != NULL) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

        self.visited++;
        if ((self.visited & 2047) == 0) {
            if (NSProcessInfo.processInfo.systemUptime > self.deadline) {
                self.timedOut = YES;
                self.stopDirectory = dir;
                break;
            }
            if (self.visited > self.maxEntries) {
                self.budgetHit = YES;
                self.stopDirectory = dir;
                break;
            }
        }

        NSString *name = [NSString stringWithUTF8String:raw];
        if (name.length == 0) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        // d_type 在 APFS 上可用；DT_UNKNOWN 时退回 lstat。
        BOOL isDir = NO, isLink = NO;
        if (entry->d_type == DT_DIR) {
            isDir = YES;
        } else if (entry->d_type == DT_LNK) {
            isLink = YES;
        } else if (entry->d_type == DT_UNKNOWN) {
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) == 0) {
                isDir = S_ISDIR(st.st_mode);
                isLink = S_ISLNK(st.st_mode);
            }
        }

        if (isDir && [name isEqualToString:@"mmexpt"]) {
            [self.exptDirs addObject:full];
            [self.tree appendFormat:@"%@★ %@  ← 实验目录\n", [self indentForDepth:depth], name];
            self.treeLines++;
            continue; // 目录本身就是目标，不再下钻
        }

        if (WCNameHasExpt(name)) {
            [self.exptish addObject:full];
            if (self.exptish.count > 200) [self.exptish removeObjectAtIndex:0];
        }

        if (depth <= 2 && self.treeLines < kTreeLineLimit) {
            [self.tree appendFormat:@"%@%@%@\n",
             [self indentForDepth:depth], name, isDir ? @"/" : (isLink ? @" →" : @"")];
            self.treeLines++;
        }

        if (isDir && !isLink) [childDirs addObject:@[full, @(depth + 1)]];
    }
    closedir(handle);

    if (depth == 0) {
        [childDirs sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            NSInteger priorityA = WCRootPriority([a[0] lastPathComponent]);
            NSInteger priorityB = WCRootPriority([b[0] lastPathComponent]);
            if (priorityA != priorityB) return priorityA < priorityB ? NSOrderedAscending : NSOrderedDescending;
            return [a[0] compare:b[0]];
        }];
    }
    // 反序压栈，保证按顺序出栈。
    for (NSArray *child in childDirs.reverseObjectEnumerator) {
        [stack addObject:child];
    }
}

@end

/// 完整扫描确认没有 mmexpt 时，列出微信的账号缓存目录候选。
/// 微信为每个登录过的账号建 <容器>/Library/Caches/<32 位十六进制>/，
/// 当前账号通常是最新修改的那个。
static NSArray<NSString *> *WCCandidateCacheDirectories(NSString *container, NSMutableString *log) {
    NSString *caches = [container stringByAppendingPathComponent:@"Library/Caches"];
    int error = 0;
    NSArray<NSString *> *children = WCListDirectory(caches, &error);
    if (!children) {
        [log appendFormat:@"\n无法列出 Library/Caches（errno=%d %s），没有候选目录。\n",
         error, strerror(error)];
        return @[];
    }

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *name in children) {
        if (name.length != 32 || !WCHasHexShape(name)) continue;
        NSString *full = [caches stringByAppendingPathComponent:name];
        if (!WCIsDirectory(full)) continue;
        NSDictionary *attributes = [files attributesOfItemAtPath:full error:NULL];
        NSDate *modified = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        int inner = 0;
        NSArray<NSString *> *entries = WCListDirectory(full, &inner);
        [items addObject:@{
            @"path": full,
            @"date": modified,
            @"count": @(entries.count),
        }];
    }

    if (items.count == 0) {
        [log appendString:@"\n没有任何 32 位十六进制的账号缓存目录；"
                           @"微信可能还没登录过，或缓存被清理过。\n"];
        return @[];
    }

    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]];
    }];

    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"MM-dd HH:mm";
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [log appendString:@"\n── 没有 mmexpt：可选的账号缓存目录（按最近修改排序）──\n"];
    for (NSDictionary *item in items) {
        [paths addObject:item[@"path"]];
        [log appendFormat:@"  %@  %4lu 项  %@\n",
         [formatter stringFromDate:item[@"date"]],
         (unsigned long)[item[@"count"] unsignedIntegerValue],
         item[@"path"]];
    }
    [log appendString:@"  在其中一个下面创建空 mmexpt 即可继续；"
                       @"通常最近修改的那个就是当前账号。\n"];
    return paths;
}

#pragma mark - 扫描入口

@implementation WCExptScanReport
@end

WCExptScanOptions WCExptScanOptionsDefault(void) {
    WCExptScanOptions options;
    options.maxEntries = 20000000;
    options.maxDirectories = 500000;
    options.timeoutSeconds = 120.0;
    options.fullScan = 1;
    return options;
}

WCExptScanReport *WCExptScanRun(WCExptScanOptions options) {
    if (options.maxEntries == 0) options.maxEntries = 20000000;
    if (options.maxDirectories == 0) options.maxDirectories = 500000;
    if (options.timeoutSeconds <= 0) options.timeoutSeconds = 120.0;

    WCExptScanReport *report = [WCExptScanReport new];
    report.directories = @[];
    report.candidateCacheDirectories = @[];
    report.complete = NO;
    report.containerVerified = NO;

    NSMutableString *log = [NSMutableString string];
    NSString *container = WCWeChatDataContainer(&log);
    if (!container) {
        [log appendString:@"\n❌ 没有定位到微信数据容器，扫描无法开始。\n"];
        report.text = log;
        return report;
    }
    report.container = container;

    NSString *identifier = WCContainerIdentifier(container, NULL);
    report.containerIdentifier = identifier;
    report.containerVerified = [identifier isEqualToString:kWeChatBundleID];

    BOOL verifiedByStructure = NO;
    if (!report.containerVerified && identifier.length == 0) {
        verifiedByStructure = WCContainerLooksLikeWeChat(container);
        if (verifiedByStructure) report.containerVerified = YES;
    }

    [log appendString:@"\n── 容器 ──\n"];
    [log appendFormat:@"容器：%@\n", container];
    if (identifier.length) {
        [log appendFormat:@"系统元数据标识：%@%@\n", identifier,
         report.containerVerified ? @"（✅ 与 com.tencent.xin 一致）" : @"（⚠️ 不是微信，结论不可信）"];
    } else if (verifiedByStructure) {
        [log appendString:@"系统元数据标识：读不到（结构校验通过，按 com.tencent.xin 处理）\n"];
    } else {
        [log appendString:@"系统元数据标识：读不到（按特征路径推断，结论需人工复核）\n"];
    }

    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    [log appendFormat:@"授权容器根 → %@\n", method ?: @"(nil)"];
    if (token < 0) {
        [log appendString:@"❌ 容器根授权失败，无法遍历。\n"];
        report.text = log;
        return report;
    }

    NSMutableArray<NSString *> *directories = [NSMutableArray array];
    [log appendString:@"\n── 第一阶段：已知布局探测 ──\n"];
    WCProbeKnownLayouts(container, directories, log);

    WCTreeScan *scan = nil;
    if (options.fullScan) {
        scan = [WCTreeScan new];
        scan.maxEntries = options.maxEntries;
        scan.maxDirectories = options.maxDirectories;
        scan.deadline = NSProcessInfo.processInfo.systemUptime + options.timeoutSeconds;

        NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
        [log appendString:@"\n── 第二阶段：全树遍历 ──\n"];
        [scan scanRoot:container];
        NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - began;

        NSMutableOrderedSet<NSString *> *merged = [NSMutableOrderedSet orderedSetWithArray:directories];
        for (NSString *path in scan.exptDirs) [merged addObject:path];
        directories = [merged.array mutableCopy];

        [log appendFormat:@"访问条目 %llu，进入目录 %llu，opendir 失败 %llu，深度超限 %llu，"
                           @"跳过符号链接 %llu\n用时 %.2fs\n",
         scan.visited, scan.dirs, scan.openFailed, scan.depthLimited,
         scan.symlinksSkipped, elapsed];
    }

    NSMutableArray<NSString *> *incompleteReasons = [NSMutableArray array];
    if (!options.fullScan) [incompleteReasons addObject:@"只做了已知布局探测（未做全树遍历）"];
    if (scan.timedOut) {
        [incompleteReasons addObject:[NSString stringWithFormat:@"超时 %.0fs（停在 %@）",
                                      options.timeoutSeconds, scan.stopDirectory ?: @"?"]];
    }
    if (scan.budgetHit) {
        [incompleteReasons addObject:[NSString stringWithFormat:@"条目/目录预算用尽（停在 %@）",
                                      scan.stopDirectory ?: @"?"]];
    }
    if (scan.depthLimited > 0) {
        [incompleteReasons addObject:[NSString stringWithFormat:@"%llu 个目录超过 %ld 层未下钻",
                                      scan.depthLimited, (long)kMaxScanDepth]];
    }
    if (scan.openFailed > 0) {
        [incompleteReasons addObject:[NSString stringWithFormat:@"%llu 个目录 opendir 失败（权限或竞态）",
                                      scan.openFailed]];
    }
    if (scan.pendingDirectories > 0) {
        [incompleteReasons addObject:[NSString stringWithFormat:@"还有 %lu 个目录没展开",
                                      (unsigned long)scan.pendingDirectories]];
    }
    report.complete = (incompleteReasons.count == 0);

    [log appendString:@"\n── 完整性 ──\n"];
    if (report.complete) {
        [log appendString:@"✅ 完整：没有触发预算、超时、深度或权限中止。\n"];
    } else {
        [log appendString:@"❌ 不完整：\n"];
        for (NSString *reason in incompleteReasons) [log appendFormat:@"  - %@\n", reason];
        if (scan.incomplete.count) {
            [log appendString:@"  未完成下钻的目录（最多 60 条）：\n"];
            for (NSString *item in scan.incomplete) [log appendFormat:@"    %@\n", item];
        }
    }

    if (scan) {
        [log appendString:@"\n── 容器结构（深度 ≤ 2，最多 400 行）──\n"];
        [log appendString:scan.tree];
        if (scan.treeLines >= kTreeLineLimit) [log appendString:@"…（结构输出已达上限）\n"];

        if (scan.exptish.count) {
            [log appendFormat:@"\n── 名字带 expt 的条目（%lu 个，最多列 40）──\n",
             (unsigned long)scan.exptish.count];
            NSUInteger shown = 0;
            for (NSString *path in scan.exptish) {
                if (shown++ >= 40) break;
                [log appendFormat:@"  %@\n", path];
            }
        }
    }

    NSArray<NSString *> *sorted = [directories sortedArrayUsingSelector:@selector(compare:)];
    report.directories = sorted;

    [log appendString:@"\n── 结果 ──\n"];
    if (sorted.count) {
        [log appendFormat:@"命中 mmexpt %lu 个：\n", (unsigned long)sorted.count];
        for (NSString *path in sorted) [log appendFormat:@"  %@\n", path];
        if (!report.complete) {
            [log appendString:@"⚠️ 遍历不完整：可能还有其它账号的 mmexpt 没被发现。\n"];
        }
    } else if (report.complete && report.containerVerified) {
        [log appendFormat:@"已完整遍历微信容器（%llu 个条目），确实没有名为 mmexpt 的目录。\n"
                           @"如果微信已登录过，说明这个版本/账号还没落盘实验缓存。\n",
         scan ? scan.visited : 0];
    } else {
        [log appendString:@"没有找到 mmexpt，但本次扫描不完整或容器身份未确认 —— "
                           @"不能据此判定“没有”。\n"];
    }

    // 只有在“完整 + 身份已确认 + 确实没有”时才给候选目录，
    // 避免拿一份被截断的结论去微信容器里建目录。
    if (sorted.count == 0 && report.complete && report.containerVerified) {
        report.candidateCacheDirectories = WCCandidateCacheDirectories(container, log);
    }

    WCReleaseAccess(token);
    report.text = log;
    return report;
}

NSArray<NSString *> *WCExptDirectories(NSString **diagnostic) {
    WCExptScanReport *report = WCExptScanRun(WCExptScanOptionsDefault());
    if (diagnostic) *diagnostic = report.text;
    return report.directories;
}
