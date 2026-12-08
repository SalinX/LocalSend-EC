#import "LSDevice.h"
#import <stdint.h>

@interface LSDeviceChannel ()
@property (nonatomic, copy, readwrite) NSString *host;
@property (nonatomic, assign, readwrite) NSUInteger port;
@property (nonatomic, copy, readwrite) NSString *protocol;
@property (nonatomic, assign, readwrite) LSDeviceChannelOutboundStatus outboundStatus;
@property (nonatomic, strong, readwrite, nullable) NSDate *inboundDate;
@property (nonatomic, strong, readwrite) NSDate *lastSeen;
@end

@implementation LSDeviceChannel

- (instancetype)initWithHost:(NSString *)host
                        port:(NSUInteger)port
                    protocol:(NSString *)protocol
              outboundStatus:(LSDeviceChannelOutboundStatus)outboundStatus
                 inboundDate:(NSDate *)inboundDate
                    lastSeen:(NSDate *)lastSeen {
    self = [super init];
    if (self) {
        _host = [host copy];
        _port = port;
        _protocol = [protocol.lowercaseString copy];
        _outboundStatus = outboundStatus;
        _inboundDate = inboundDate;
        _lastSeen = lastSeen ?: [NSDate date];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    NSMutableDictionary *dictionary = [@{
        @"host": self.host,
        @"port": @(self.port),
        @"protocol": self.protocol,
        @"outboundStatus": @(self.outboundStatus),
        @"lastSeen": self.lastSeen
    } mutableCopy];
    if (self.inboundDate) dictionary[@"inboundDate"] = self.inboundDate;
    return dictionary;
}

+ (instancetype)channelWithDictionary:(NSDictionary *)dictionary {
    if (![dictionary isKindOfClass:[NSDictionary class]] ||
        ![dictionary[@"host"] isKindOfClass:[NSString class]] ||
        ![dictionary[@"port"] isKindOfClass:[NSNumber class]] ||
        ![dictionary[@"protocol"] isKindOfClass:[NSString class]]) return nil;
    NSUInteger port = [dictionary[@"port"] unsignedIntegerValue];
    NSString *protocol = [dictionary[@"protocol"] lowercaseString];
    if (port == 0 || port > UINT16_MAX ||
        (![protocol isEqualToString:@"http"] && ![protocol isEqualToString:@"https"])) return nil;
    NSInteger rawStatus = [dictionary[@"outboundStatus"] respondsToSelector:@selector(integerValue)]
        ? [dictionary[@"outboundStatus"] integerValue] : LSDeviceChannelOutboundStatusUntested;
    if (rawStatus < LSDeviceChannelOutboundStatusUntested || rawStatus > LSDeviceChannelOutboundStatusFailed) {
        rawStatus = LSDeviceChannelOutboundStatusUntested;
    }
    NSDate *lastSeen = [dictionary[@"lastSeen"] isKindOfClass:[NSDate class]] ? dictionary[@"lastSeen"] : [NSDate date];
    NSDate *inboundDate = [dictionary[@"inboundDate"] isKindOfClass:[NSDate class]] ? dictionary[@"inboundDate"] : nil;
    return [[self alloc] initWithHost:dictionary[@"host"]
                                 port:port
                             protocol:protocol
                       outboundStatus:(LSDeviceChannelOutboundStatus)rawStatus
                          inboundDate:inboundDate
                             lastSeen:lastSeen];
}

@end

@interface LSDevice ()
@property (nonatomic, copy, readwrite) NSString *alias;
@property (nonatomic, copy, readwrite) NSString *deviceType;
@property (nonatomic, copy, readwrite) NSString *deviceModel;
@property (nonatomic, copy, readwrite) NSString *version;
@property (nonatomic, copy, readwrite) NSString *fingerprint;
@property (nonatomic, copy, readwrite) NSString *host;
@property (nonatomic, copy, readwrite) NSString *protocol;
@property (nonatomic, assign, readwrite) NSUInteger port;
@property (nonatomic, assign, readwrite) BOOL supportsDownload;
@property (nonatomic, strong, readwrite) NSDate *lastSeen;
@property (nonatomic, copy, readwrite) NSArray<LSDeviceChannel *> *channels;
@end

@implementation LSDevice

- (instancetype)initWithAnnouncement:(NSDictionary *)announcement host:(NSString *)host {
    self = [super init];
    if (self) {
        [self updateWithAnnouncement:announcement host:host];
    }
    return self;
}

- (instancetype)initWithAnnouncement:(NSDictionary *)announcement
                                host:(NSString *)host
                            channels:(NSArray<LSDeviceChannel *> *)channels {
    self = [self initWithAnnouncement:announcement host:host];
    if (self && channels.count > 0) {
        self.channels = [channels copy];
        LSDeviceChannel *preferred = self.channels.firstObject;
        self.host = preferred.host;
        self.port = preferred.port;
        self.protocol = preferred.protocol;
        self.lastSeen = preferred.lastSeen;
        for (LSDeviceChannel *channel in self.channels) {
            if ([channel.lastSeen compare:self.lastSeen] == NSOrderedDescending) self.lastSeen = channel.lastSeen;
        }
    }
    return self;
}

- (LSDevice *)deviceUsingChannel:(LSDeviceChannel *)channel {
    NSDictionary *announcement = @{
        @"alias": self.alias, @"deviceType": self.deviceType, @"deviceModel": self.deviceModel,
        @"version": self.version, @"fingerprint": self.fingerprint, @"download": @(self.supportsDownload),
        @"port": @(channel.port), @"protocol": channel.protocol
    };
    return [[LSDevice alloc] initWithAnnouncement:announcement host:channel.host channels:@[channel]];
}

- (void)updateWithAnnouncement:(NSDictionary *)announcement host:(NSString *)host {
    self.alias = [announcement[@"alias"] isKindOfClass:[NSString class]] ? announcement[@"alias"] : NSLocalizedString(@"LocalSend device", nil);
    self.deviceType = [announcement[@"deviceType"] isKindOfClass:[NSString class]] ? announcement[@"deviceType"] : @"desktop";
    self.deviceModel = [announcement[@"deviceModel"] isKindOfClass:[NSString class]] ? announcement[@"deviceModel"] : @"";
    self.version = [announcement[@"version"] isKindOfClass:[NSString class]] ? announcement[@"version"] : @"";
    self.fingerprint = [announcement[@"fingerprint"] isKindOfClass:[NSString class]] ? announcement[@"fingerprint"] : @"";
    self.host = host;
    self.protocol = [announcement[@"protocol"] isKindOfClass:[NSString class]] ? [announcement[@"protocol"] lowercaseString] : @"http";
    self.port = [announcement[@"port"] isKindOfClass:[NSNumber class]] ? [announcement[@"port"] unsignedIntegerValue] : 53317;
    self.supportsDownload = [announcement[@"download"] isKindOfClass:[NSNumber class]] && [announcement[@"download"] boolValue];
    self.lastSeen = [NSDate date];
    if (host.length && self.port > 0 && self.port <= UINT16_MAX &&
        ([self.protocol isEqualToString:@"http"] || [self.protocol isEqualToString:@"https"])) {
        self.channels = @[[[LSDeviceChannel alloc] initWithHost:host
                                                          port:self.port
                                                      protocol:self.protocol
                                                outboundStatus:LSDeviceChannelOutboundStatusUntested
                                                   inboundDate:nil
                                                      lastSeen:self.lastSeen]];
    } else {
        self.channels = @[];
    }
}

@end
