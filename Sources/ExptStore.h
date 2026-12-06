//
//  ExptStore.h
//  微信 mmexpt 实验缓存的读取、扫描、改写、备份与还原。
//
//  目标路径（由微信 8.0.81 反汇编确认）：
//    <微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/
//      exptappkey.cache   NSDictionary<NSString, NSString>  key -> exptId   （优先路径）
//      exptappitem.cache  NSDictionary<NSString, MMExptItem> exptId -> item  （值在 exptArgs）
//      exptkey.cache / exptitem.cache                      回退路径
//
//  所有读写都在沙盒扩展保护下进行：每次操作先为 mmexpt 目录申请扩展，结束即释放。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 液态玻璃主开关（+[WCUIConfig isLiquidGlassRedesignEnabled] 读取）
extern NSString *const WCExptKeyLiquidGlass;
/// Duo 搜索新样式（+[FTSWebSearchMgr isDuoNewStyleEnabled] 读取）
extern NSString *const WCExptKeyDuoSearch;

@interface WCExptFile : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic) unsigned long long size;
@property (nonatomic, copy, nullable) NSDate *modified;
@end

@interface WCExptHit : NSObject
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *key;
@property (nonatomic) NSUInteger keyOffset;
@property (nonatomic, copy, nullable) NSString *currentValue;
@property (nonatomic) NSUInteger valueOffset;
@property (nonatomic) NSUInteger valueLength;
@property (nonatomic) NSUInteger candidateCount;
@property (nonatomic, copy, nullable) NSString *context;
@end

@interface WCExptStore : NSObject

/// 列出 mmexpt 目录下的文件。
+ (NSArray<WCExptFile *> *)filesInDirectory:(NSString *)dir diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 读取文件内容。
+ (nullable NSData *)readFile:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 写入文件内容（整文件覆盖）。
+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 导出文件的 protobuf 结构文本，供人工确认 schema。
+ (nullable NSString *)dumpFile:(NSString *)path maxNodes:(NSUInteger)maxNodes diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 在目录下所有文件里查找实验 key，返回命中列表。
+ (NSArray<WCExptHit *> *)scanKey:(NSString *)key inDirectory:(NSString *)dir diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 把命中项的值改成 value。会自动备份原文件。
/// 等长时走原地改写（零风险）；变长时走整体重编码，且必须通过往返校验才允许写入。
+ (BOOL)applyValue:(NSString *)value toHit:(WCExptHit *)hit diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 备份根目录（App 沙盒 Documents/Backups，可用「文件」App 或 iTunes 导出）。
+ (NSString *)backupRoot;

/// 列出已有备份（按时间倒序）。
+ (NSArray<NSString *> *)listBackups;

/// 从指定备份还原到 mmexpt 目录。
+ (BOOL)restoreFromBackup:(NSString *)backupName toDirectory:(NSString *)dir diagnostic:(NSString *_Nullable *_Nullable)diag;

@end

NS_ASSUME_NONNULL_END
