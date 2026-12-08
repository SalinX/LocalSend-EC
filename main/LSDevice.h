#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LSDeviceChannelOutboundStatus) {
    LSDeviceChannelOutboundStatusUntested = 0,
    LSDeviceChannelOutboundStatusReachable,
    LSDeviceChannelOutboundStatusFailed
};

@interface LSDeviceChannel : NSObject <NSCopying>

@property (nonatomic, copy, readonly) NSString *host;
@property (nonatomic, assign, readonly) NSUInteger port;
@property (nonatomic, copy, readonly) NSString *protocol;
@property (nonatomic, assign, readonly) LSDeviceChannelOutboundStatus outboundStatus;
@property (nonatomic, strong, readonly, nullable) NSDate *inboundDate;
@property (nonatomic, strong, readonly) NSDate *lastSeen;

- (instancetype)initWithHost:(NSString *)host
                        port:(NSUInteger)port
                    protocol:(NSString *)protocol
              outboundStatus:(LSDeviceChannelOutboundStatus)outboundStatus
                 inboundDate:(nullable NSDate *)inboundDate
                    lastSeen:(NSDate *)lastSeen;
- (NSDictionary<NSString *, id> *)dictionaryRepresentation;
+ (nullable instancetype)channelWithDictionary:(NSDictionary *)dictionary;

@end

@interface LSDevice : NSObject

@property (nonatomic, copy, readonly) NSString *alias;
@property (nonatomic, copy, readonly) NSString *deviceType;
@property (nonatomic, copy, readonly) NSString *deviceModel;
@property (nonatomic, copy, readonly) NSString *version;
@property (nonatomic, copy, readonly) NSString *fingerprint;
@property (nonatomic, copy, readonly) NSString *host;
@property (nonatomic, copy, readonly) NSString *protocol;
@property (nonatomic, assign, readonly) NSUInteger port;
@property (nonatomic, assign, readonly) BOOL supportsDownload;
@property (nonatomic, strong, readonly) NSDate *lastSeen;
@property (nonatomic, copy, readonly) NSArray<LSDeviceChannel *> *channels;

- (instancetype)initWithAnnouncement:(NSDictionary *)announcement host:(NSString *)host;
- (instancetype)initWithAnnouncement:(NSDictionary *)announcement
                                host:(NSString *)host
                            channels:(NSArray<LSDeviceChannel *> *)channels;
- (void)updateWithAnnouncement:(NSDictionary *)announcement host:(NSString *)host;
- (LSDevice *)deviceUsingChannel:(LSDeviceChannel *)channel;

@end

NS_ASSUME_NONNULL_END
