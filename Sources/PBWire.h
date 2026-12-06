//
//  PBWire.h
//  通用 protobuf 线格式解析 / 导出 / 原地改写。
//
//  微信的 PBCoder 底层就是 protobuf 线格式（CodedInputData::readFixed64 / readSFixed64 / varint /
//  length-delimited），所以这里实现一个不依赖 schema 的通用解析器：既能导出结构供人工确认，
//  也能按绝对偏移做等长原地改写（不重算任何长度前缀，风险最低）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, PBWireType) {
    PBWireTypeVarint     = 0,
    PBWireTypeFixed64    = 1,
    PBWireTypeBytes      = 2,
    PBWireTypeStartGroup = 3,
    PBWireTypeEndGroup   = 4,
    PBWireTypeFixed32    = 5,
};

/// 展平后的一棵 protobuf 树里的一个节点。
@interface PBNode : NSObject
@property (nonatomic) NSInteger parent;          ///< 父节点在数组中的下标，根为 -1
@property (nonatomic) NSUInteger depth;          ///< 嵌套深度，根的子节点为 0
@property (nonatomic) uint32_t number;           ///< field number
@property (nonatomic) PBWireType wireType;
@property (nonatomic) NSUInteger absOffset;      ///< payload 在整份数据中的绝对偏移
@property (nonatomic) NSUInteger length;         ///< payload 字节数
@property (nonatomic) uint64_t varint;           ///< wireType == Varint 时的数值
@property (nonatomic, copy) NSData *payload;
@property (nonatomic, copy, nullable) NSString *text;   ///< payload 能解码为可打印 UTF-8 时非空
@property (nonatomic) BOOL hasChildren;          ///< payload 本身又解析出了子字段
@property (nonatomic) BOOL suppressChildren;     ///< 改写后置 YES，重新序列化时忽略其子节点
@end

/// 把 data 当作 protobuf 解析并展平。解析失败时返回能解析出的部分（可能为空）。
/// maxDepth 限制递归深度，防止把纯字符串误判成嵌套消息。
NSArray<PBNode *> *PBFlatten(NSData *data, NSUInteger maxDepth);

/// 在整份数据里查找 needle（UTF-8）的所有绝对偏移。
NSArray<NSNumber *> *PBFindOffsets(NSData *data, NSString *needle);

/// 展平树中 text == needle 的节点。
NSArray<PBNode *> *PBFindNodesByText(NSArray<PBNode *> *flat, NSString *needle);

/// 在 keyNode 的同一个父节点里，找出位于它之后、且看起来像"值"的字段。
/// 判据：length-delimited、长度 1~32、文本是数字或布尔字面量。
NSArray<PBNode *> *PBValueCandidates(NSArray<PBNode *> *flat, PBNode *keyNode);

/// 把 raw 中 absOffset 处、长度与 replacement 相同的字节替换掉，返回新数据。
/// 长度不同则返回 nil（调用方应改用整体重编码）。
NSData *_Nullable PBPatchInPlace(NSData *raw, NSUInteger absOffset, NSData *replacement);

/// 替换某个节点的 payload（允许变长），并标记忽略其原有子节点。
void PBSetPayload(NSArray<PBNode *> *flat, PBNode *node, NSData *newPayload);

/// 把展平树重新序列化成字节。
/// 安全闸门：先用未改动的树做一次往返校验，只有结果与 original 逐字节完全一致才返回数据，
/// 否则返回 nil —— 说明解析不完整（例如含 group 或尾部脏数据），此时禁止任何改写。
NSData *_Nullable PBReserialize(NSArray<PBNode *> *flat, NSData *original);

/// 生成便于人工阅读的结构导出文本。
NSString *PBDump(NSArray<PBNode *> *flat, NSUInteger maxNodes);

NS_ASSUME_NONNULL_END
