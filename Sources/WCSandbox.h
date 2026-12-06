//
//  WCSandbox.h
//  沙盒扩展获取 + 微信数据容器定位。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本 App 签名里带的所有 App Group。
NSArray<NSString *> *WCEntitledAppGroups(void);

/// 选出一个可用的 App Group（优先本工程自己的）。
NSString *_Nullable WCResolvedAppGroup(void);

/// 为 path 申请沙盒扩展。成功返回 handle（>=0），失败返回 -1。
/// method 输出本次成功/失败的原因说明，用于诊断。
int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method);

/// 释放 WCGrantAccess 拿到的 handle。
void WCReleaseAccess(int64_t handle);

/// 定位微信的 Data 容器根目录，例如
/// /private/var/mobile/Containers/Data/Application/<UUID>
/// 返回前会用容器元数据（MCMMetadataIdentifier）核对身份，避免把
/// 本 App 自己容器里缓存的 com.tencent.xin.png 之类误当成微信容器。
/// 失败返回 nil，diagnostic 输出尝试过程。
NSString *_Nullable WCWeChatDataContainer(NSString *_Nullable *_Nullable diagnostic);

#pragma mark - 扫描

/// 扫描参数。所有字段填 0 表示使用默认值：
/// maxEntries 20,000,000 / maxDirectories 500,000 / timeout 120s / fullScan 1
typedef struct {
    NSUInteger maxEntries;      ///< 最多访问多少个目录项
    NSUInteger maxDirectories;  ///< 最多进入多少个目录
    double timeoutSeconds;      ///< 全树遍历的总超时
    NSInteger fullScan;         ///< 1 = 已知布局 + 全树遍历；0 = 只做已知布局探测
} WCExptScanOptions;

FOUNDATION_EXPORT WCExptScanOptions WCExptScanOptionsDefault(void);

/// 一次扫描的完整结果。text 是给「诊断」页直接展示的多行报告，
/// 里面包含容器身份、两阶段扫描统计、完整性判定和命中列表。
@interface WCExptScanReport : NSObject
@property (nonatomic, copy) NSArray<NSString *> *directories;   ///< 命中的 mmexpt 目录（绝对路径）
/// 完整扫描确认没有 mmexpt 时，微信的账号缓存目录候选
/// （<容器>/Library/Caches/<32 位十六进制>，按最近修改排序）。
/// 只有 complete && containerVerified 时才会填，避免拿不完整的结论去建目录。
@property (nonatomic, copy) NSArray<NSString *> *candidateCacheDirectories;
@property (nonatomic, copy) NSString *text;                      ///< 完整诊断文本
@property (nonatomic, assign) BOOL complete;                     ///< 是否没有被预算/超时/深度/权限截断
@property (nonatomic, assign) BOOL containerVerified;            ///< 容器身份是否被系统元数据确认
@property (nonatomic, copy, nullable) NSString *container;       ///< 容器根
@property (nonatomic, copy, nullable) NSString *containerIdentifier; ///< MCMMetadataIdentifier
@end

/// 执行一次完整扫描（两阶段 + 完整性判定）。
/// 只有 complete == YES 且 containerVerified == YES 时，
/// “没有 mmexpt” 这个结论才是可信的。
FOUNDATION_EXPORT WCExptScanReport *WCExptScanRun(WCExptScanOptions options);

/// 兼容旧接口：等价于 WCExptScanRun(WCExptScanOptionsDefault())。
NSArray<NSString *> *WCExptDirectories(NSString *_Nullable *_Nullable diagnostic);

NS_ASSUME_NONNULL_END
