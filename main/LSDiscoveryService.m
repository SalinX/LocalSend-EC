#ifndef __APPLE_USE_RFC_3542
#define __APPLE_USE_RFC_3542 1
#endif
#import "LSDiscoveryService.h"
#import "LSDevice.h"
#import "LSHTTPClient.h"
#import "LSIdentityManager.h"
#import "LSSettingsStore.h"
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <net/if_dl.h>
#import <netdb.h>
#import <sys/socket.h>
#import <string.h>
#import <unistd.h>

#ifndef IPV6_RECVPKTINFO
#define IPV6_RECVPKTINFO 61
#endif
#ifndef IPV6_PKTINFO
#define IPV6_PKTINFO 46
#endif

static const char *LSIPv6MulticastGroup = "ff12::fd3a:e420";
static const NSTimeInterval LSDeviceExpiration = 30.0;
static const NSTimeInterval LSChannelRecheckInterval = 10.0;

static NSInteger LSDeviceChannelPriority(LSDeviceChannel *channel) {
    switch (channel.outboundStatus) {
        case LSDeviceChannelOutboundStatusReachable: return 0;
        case LSDeviceChannelOutboundStatusUntested: return 1;
        case LSDeviceChannelOutboundStatusFailed: return 2;
    }
    return 3;
}

static NSInteger LSDeviceChannelAddressPriority(LSDeviceChannel *channel) {
    NSString *host = [[channel.host componentsSeparatedByString:@"%"] firstObject];
    struct in6_addr address6;
    if (inet_pton(AF_INET6, host.UTF8String, &address6) == 1) {
        return IN6_IS_ADDR_LINKLOCAL(&address6) ? 2 : 0;
    }
    struct in_addr address4;
    return inet_pton(AF_INET, host.UTF8String, &address4) == 1 ? 1 : 3;
}

@interface LSDiscoveryService ()
@property (nonatomic, copy, readwrite) NSString *deviceName;
@property (nonatomic, copy, readwrite) NSString *fingerprint;
@property (nonatomic, strong) LSSettingsStore *settingsStore;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LSDevice *> *devicesByFingerprint;
@property (nonatomic, strong) NSMutableSet<NSString *> *probingEndpoints;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *discoveryLogs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSDictionary<NSString *, id> *> *> *deviceLogsByFingerprint;
@property (nonatomic, copy) NSSet<NSString *> *allowedInterfaceNames;
@property (nonatomic, copy) NSArray<NSDictionary *> *joinedInterfaces;
@property (nonatomic, strong) dispatch_source_t readSource;
@property (nonatomic, strong) dispatch_source_t ipv6ReadSource;
@property (nonatomic, strong) dispatch_source_t announceTimer;
@property (nonatomic, assign) int socketFD;
@property (nonatomic, assign) int ipv6SocketFD;
@property (nonatomic, copy) NSArray<NSNumber *> *ipv6Interfaces;
@property (nonatomic) NSUInteger listeningPort;
@property (nonatomic) BOOL advertisesHTTPS;
@property (nonatomic) BOOL advertisesDownload;
@property (nonatomic, copy) NSString *listeningMulticastGroup;
@property (nonatomic, assign) NSUInteger probeGeneration;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *endpointChecks;
@property (nonatomic, assign) NSUInteger announcementGeneration;
@end

@implementation LSDiscoveryService

- (instancetype)initWithDeviceName:(NSString *)deviceName fingerprint:(NSString *)fingerprint settingsStore:(LSSettingsStore *)settingsStore {
    self = [super init];
    if (self) {
        _deviceName = [deviceName copy];
        _fingerprint = [fingerprint copy];
        _settingsStore = settingsStore;
        _queue = dispatch_queue_create("org.localsend.discovery", DISPATCH_QUEUE_SERIAL);
        _devicesByFingerprint = [NSMutableDictionary dictionary];
        _probingEndpoints = [NSMutableSet set];
        _endpointChecks = [NSMutableDictionary dictionary];
        _discoveryLogs = [NSMutableArray array];
        _deviceLogsByFingerprint = [NSMutableDictionary dictionary];
        _socketFD = -1;
        _ipv6SocketFD = -1;
    }
    return self;
}

- (NSArray<NSDictionary<NSString *, id> *> *)discoveryLogEntries {
    __block NSArray *entries;
    dispatch_sync(self.queue, ^{ entries = [self.discoveryLogs copy]; });
    return entries ?: @[];
}

- (void)clearDiscoveryLog {
    dispatch_sync(self.queue, ^{
        [self.discoveryLogs removeAllObjects];
        [self.deviceLogsByFingerprint removeAllObjects];
    });
}

- (void)recordDiscoveryEvent:(NSString *)event host:(NSString *)host {
    [self recordDiscoveryEvent:event host:host fingerprint:nil details:nil];
}

- (void)recordDiscoveryEvent:(NSString *)event host:(NSString *)host fingerprint:(NSString *)fingerprint {
    [self recordDiscoveryEvent:event host:host fingerprint:fingerprint details:nil];
}

- (void)recordDiscoveryEvent:(NSString *)event
                        host:(NSString *)host
                 fingerprint:(NSString *)fingerprint
                     details:(NSDictionary<NSString *, id> *)details {
    NSMutableDictionary *entry = [@{@"date": [NSDate date], @"event": event, @"host": host ?: @""} mutableCopy];
    if (fingerprint.length > 0) entry[@"fingerprint"] = fingerprint;
    if (details.count > 0) [entry addEntriesFromDictionary:details];
    [self.discoveryLogs insertObject:entry atIndex:0];
    if (self.discoveryLogs.count > 500) [self.discoveryLogs removeLastObject];
    if (fingerprint.length > 0) {
        NSString *key = fingerprint.uppercaseString;
        NSMutableArray *entries = self.deviceLogsByFingerprint[key];
        if (!entries) {
            entries = [NSMutableArray array];
            self.deviceLogsByFingerprint[key] = entries;
        }
        [entries insertObject:entry atIndex:0];
        if (entries.count > 50) [entries removeLastObject];
        if (self.deviceLogsByFingerprint.count > 500) {
            [self.deviceLogsByFingerprint removeObjectForKey:self.deviceLogsByFingerprint.allKeys.firstObject];
        }
    }
}

- (NSArray<NSDictionary<NSString *, id> *> *)deviceLogEntriesForFingerprint:(NSString *)fingerprint {
    if (fingerprint.length == 0) return @[];
    __block NSArray *entries;
    NSString *key = fingerprint.uppercaseString;
    dispatch_sync(self.queue, ^{ entries = [self.deviceLogsByFingerprint[key] copy]; });
    return entries ?: @[];
}

- (void)recordConnectionEventForDevice:(LSDevice *)device direction:(NSString *)direction error:(NSError *)error {
    if (!device.host.length || !device.fingerprint.length) return;
    BOOL outbound = [direction isEqualToString:@"outbound"];
    BOOL reachable = !error;
    NSString *event = nil;
    if (outbound) {
        event = NSLocalizedString(reachable ? @"Outgoing connection to %@ succeeded" : @"Outgoing connection to %@ failed", nil);
    } else {
        event = NSLocalizedString(@"Incoming LocalSend registration from %@", nil);
    }
    NSDictionary *details = @{
        @"port": @(device.port),
        @"protocol": device.protocol ?: @"http",
        @"alias": device.alias ?: device.host,
        @"direction": direction,
        @"reachable": @(reachable)
    };
    [self recordDiscoveryEvent:[NSString stringWithFormat:event, device.alias ?: device.host]
                           host:device.host
                    fingerprint:device.fingerprint
                        details:details];
}

- (void)recordOutboundConnectionToDevice:(LSDevice *)device error:(NSError *)error {
    dispatch_async(self.queue, ^{
        [self updateOutboundConnectionToDevice:device error:error];
    });
}

- (void)updateOutboundConnectionToDevice:(LSDevice *)device error:(NSError *)error {
    [self recordConnectionEventForDevice:device direction:@"outbound" error:error];
    NSString *fingerprint = device.fingerprint.uppercaseString;
    if (fingerprint.length == 0) return;
    LSDevice *existing = self.devicesByFingerprint[fingerprint];
    if ([existing.protocol isEqualToString:@"https"] && [device.protocol isEqualToString:@"http"]) return;
    LSDeviceChannelOutboundStatus status = error ? LSDeviceChannelOutboundStatusFailed : LSDeviceChannelOutboundStatusReachable;
    LSDevice *updated = [self mergedDevice:device existingDevice:existing outboundStatus:@(status) inboundObserved:NO];
    if (updated.channels.count > 0) {
        self.devicesByFingerprint[fingerprint] = updated;
        [self publishDevices];
    }
}

- (void)recordInboundConnectionFromDevice:(LSDevice *)device {
    dispatch_async(self.queue, ^{
        [self recordConnectionEventForDevice:device direction:@"inbound" error:nil];
        NSString *fingerprint = device.fingerprint.uppercaseString;
        if (fingerprint.length == 0) return;
        LSDevice *existing = self.devicesByFingerprint[fingerprint];
        LSDevice *updated = [self mergedDevice:device existingDevice:existing outboundStatus:nil inboundObserved:YES];
        if (updated.channels.count > 0) {
            self.devicesByFingerprint[fingerprint] = updated;
            [self publishDevices];
        }
    });
}

- (LSDevice *)mergedDevice:(LSDevice *)device
            existingDevice:(LSDevice *)existingDevice
            outboundStatus:(NSNumber *)outboundStatus
             inboundObserved:(BOOL)inboundObserved {
    NSMutableArray<LSDeviceChannel *> *channels = [NSMutableArray array];
    NSMutableArray<LSDeviceChannel *> *candidates = [NSMutableArray array];
    [candidates addObjectsFromArray:existingDevice.channels ?: @[]];
    [candidates addObjectsFromArray:device.channels ?: @[]];
    NSDate *observedAt = [NSDate date];
    NSDate *expirationDate = [observedAt dateByAddingTimeInterval:-LSDeviceExpiration];

    for (LSDeviceChannel *candidate in candidates) {
        if ([device.protocol isEqualToString:@"https"] && [candidate.protocol isEqualToString:@"http"]) continue;
        NSUInteger matchingIndex = [channels indexOfObjectPassingTest:^BOOL(LSDeviceChannel *existing, NSUInteger index, BOOL *stop) {
            return [existing.host isEqualToString:candidate.host] && existing.port == candidate.port &&
                [existing.protocol isEqualToString:candidate.protocol];
        }];
        LSDeviceChannel *previous = matchingIndex == NSNotFound ? nil : channels[matchingIndex];
        BOOL isObservedEndpoint = [candidate.host isEqualToString:device.host] &&
            candidate.port == device.port && [candidate.protocol isEqualToString:device.protocol];
        LSDeviceChannelOutboundStatus status = previous ? previous.outboundStatus : candidate.outboundStatus;
        NSDate *inboundDate = previous.inboundDate ?: candidate.inboundDate;
        NSDate *lastSeen = previous.lastSeen ?: candidate.lastSeen;
        if (isObservedEndpoint) {
            BOOL failed = outboundStatus && outboundStatus.integerValue == LSDeviceChannelOutboundStatusFailed;
            if (!failed || inboundObserved) lastSeen = observedAt;
            if (outboundStatus) status = (LSDeviceChannelOutboundStatus)outboundStatus.integerValue;
            if (inboundObserved) inboundDate = observedAt;
        }
        if ([lastSeen compare:expirationDate] == NSOrderedAscending && !isObservedEndpoint) continue;
        LSDeviceChannel *merged = [[LSDeviceChannel alloc] initWithHost:candidate.host
                                                                  port:candidate.port
                                                              protocol:candidate.protocol
                                                        outboundStatus:status
                                                           inboundDate:inboundDate
                                                              lastSeen:lastSeen];
        if (matchingIndex == NSNotFound) [channels addObject:merged];
        else channels[matchingIndex] = merged;
    }

    [channels sortUsingComparator:^NSComparisonResult(LSDeviceChannel *left, LSDeviceChannel *right) {
        NSInteger leftPriority = LSDeviceChannelPriority(left);
        NSInteger rightPriority = LSDeviceChannelPriority(right);
        if (leftPriority != rightPriority) return leftPriority < rightPriority ? NSOrderedAscending : NSOrderedDescending;
        BOOL leftSecure = [left.protocol isEqualToString:@"https"];
        BOOL rightSecure = [right.protocol isEqualToString:@"https"];
        if (leftSecure != rightSecure) return leftSecure ? NSOrderedAscending : NSOrderedDescending;
        NSInteger leftAddressPriority = LSDeviceChannelAddressPriority(left);
        NSInteger rightAddressPriority = LSDeviceChannelAddressPriority(right);
        if (leftAddressPriority != rightAddressPriority) return leftAddressPriority < rightAddressPriority ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult hostResult = [left.host localizedStandardCompare:right.host];
        if (hostResult != NSOrderedSame) return hostResult;
        if (left.port == right.port) return NSOrderedSame;
        return left.port < right.port ? NSOrderedAscending : NSOrderedDescending;
    }];

    if (channels.count == 0) return device;
    LSDeviceChannel *preferred = channels.firstObject;
    NSDictionary *announcement = @{
        @"alias": device.alias ?: NSLocalizedString(@"LocalSend device", nil),
        @"deviceType": device.deviceType ?: @"desktop",
        @"deviceModel": device.deviceModel ?: @"",
        @"version": device.version ?: @"",
        @"fingerprint": device.fingerprint ?: @"",
        @"port": @(preferred.port),
        @"protocol": preferred.protocol,
        @"download": @(device.supportsDownload)
    };
    return [[LSDevice alloc] initWithAnnouncement:announcement host:preferred.host channels:channels];
}

- (void)probeDiscoveredDevice:(LSDevice *)device {
    NSString *fingerprint = device.fingerprint.uppercaseString;
    if (fingerprint.length == 0 || device.port == 0 || device.port > UINT16_MAX ||
        self.probingEndpoints.count >= 64) return;
    NSString *endpointKey = [NSString stringWithFormat:@"%@\n%@\n%lu\n%@", fingerprint, device.host,
                            (unsigned long)device.port, device.protocol];
    if ([self.probingEndpoints containsObject:endpointKey]) return;
    NSDate *lastCheck = self.endpointChecks[endpointKey];
    if (lastCheck && [lastCheck timeIntervalSinceNow] > -LSChannelRecheckInterval) return;
    LSDevice *existing = self.devicesByFingerprint[fingerprint];
    if ([existing.protocol isEqualToString:@"https"] && [device.protocol isEqualToString:@"http"]) return;
    LSDeviceChannel *knownChannel = nil;
    for (LSDeviceChannel *channel in existing.channels) {
        if ([channel.host isEqualToString:device.host] && channel.port == device.port &&
            [channel.protocol isEqualToString:device.protocol]) {
            knownChannel = channel;
            break;
        }
    }
    [self.probingEndpoints addObject:endpointKey];
    self.endpointChecks[endpointKey] = [NSDate date];
    LSHTTPClient *client = [[LSHTTPClient alloc] initWithIdentityManager:[LSIdentityManager sharedManager]
                                                               deviceName:self.deviceName
                                                             settingsStore:self.settingsStore];
    NSUInteger generation = self.probeGeneration;
    __weak typeof(self) weakSelf = self;
    [client registerAnnouncedDevice:device completion:^(LSDevice *confirmedDevice, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        dispatch_async(self.queue, ^{
            if (generation != self.probeGeneration) return;
            [self.probingEndpoints removeObject:endpointKey];
            if (confirmedDevice) {
                [self updateOutboundConnectionToDevice:confirmedDevice error:nil];
            } else if (error && knownChannel && self.devicesByFingerprint[fingerprint]) {
                [self updateOutboundConnectionToDevice:device error:error];
            } else if (error) {
                NSString *event = [NSString stringWithFormat:NSLocalizedString(@"%@ announced itself, but registration failed: %@", nil),
                                   device.alias, error.localizedDescription];
                [self recordDiscoveryEvent:event host:device.host fingerprint:fingerprint
                                    details:@{@"port": @(device.port), @"protocol": device.protocol}];
            }
        });
    }];
}

- (void)start {
    dispatch_async(self.queue, ^{
        if (self.announceTimer) return;
        self.listeningPort = self.settingsStore.port;
        self.advertisesHTTPS = self.settingsStore.usesHTTPS;
        self.advertisesDownload = [self.settingsStore.webMode isEqualToString:@"download"];
        self.listeningMulticastGroup = self.settingsStore.multicastGroup;

        self.announceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
        dispatch_source_set_timer(self.announceTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                                  5 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
        dispatch_source_set_event_handler(self.announceTimer, ^{
            [self refreshMulticastInterfaces];
            [self sendAnnouncement:YES];
            [self removeExpiredDevices];
            for (LSDevice *device in self.devicesByFingerprint.allValues) {
                for (LSDeviceChannel *channel in device.channels)
                    [self probeDiscoveredDevice:[device deviceUsingChannel:channel]];
            }
        });
        dispatch_resume(self.announceTimer);
        [self sendAnnouncementBurst];
    });
}

- (void)refreshMulticastInterfaces {
    NSArray<NSDictionary *> *interfaces = [self.settingsStore activeNetworkInterfaces];
    if (self.socketFD >= 0 && [self.joinedInterfaces isEqualToArray:interfaces]) {
        if (self.ipv6SocketFD < 0) [self startIPv6OnInterfaces:interfaces];
        return;
    }
    [self closeMulticastSockets];
    self.joinedInterfaces = interfaces;
    [self openMulticastSocketsOnInterfaces:interfaces];
}

- (void)openMulticastSocketsOnInterfaces:(NSArray<NSDictionary *> *)interfaces {
    int socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (socketFD < 0) {
        NSLog(@"Unable to create LocalSend discovery socket: %s", strerror(errno));
        return;
    }

    int enabled = 1;
    setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
    setsockopt(socketFD, IPPROTO_IP, IP_RECVIF, &enabled, sizeof(enabled));
#ifdef SO_REUSEPORT
    setsockopt(socketFD, SOL_SOCKET, SO_REUSEPORT, &enabled, sizeof(enabled));
#endif

    struct sockaddr_in localAddress;
    memset(&localAddress, 0, sizeof(localAddress));
    localAddress.sin_len = sizeof(localAddress);
    localAddress.sin_family = AF_INET;
    localAddress.sin_port = htons((uint16_t)self.listeningPort);
    localAddress.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(socketFD, (struct sockaddr *)&localAddress, sizeof(localAddress)) != 0) {
        NSLog(@"Unable to bind LocalSend discovery port %lu: %s", (unsigned long)self.listeningPort, strerror(errno));
        close(socketFD);
        return;
    }

    NSMutableSet *allowedNames = [NSMutableSet set];
    NSString *group = self.listeningMulticastGroup;
    for (NSDictionary *interface in interfaces) {
        NSString *name = interface[@"name"];
        NSArray *addresses = interface[@"addresses"];
        if (![self.settingsStore allowsInterfaceNamed:name addresses:addresses]) continue;
        [allowedNames addObject:name];
        for (NSString *address in addresses) {
            struct ip_mreq membership = {0};
            if (inet_pton(AF_INET, address.UTF8String, &membership.imr_interface) != 1) continue;
            inet_pton(AF_INET, group.UTF8String, &membership.imr_multiaddr);
            if (setsockopt(socketFD, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, sizeof(membership)) != 0) {
                NSLog(@"Unable to join LocalSend multicast group on %@: %s", name, strerror(errno));
            }
        }
    }
    self.allowedInterfaceNames = allowedNames;

    if (fcntl(socketFD, F_SETFL, O_NONBLOCK) != 0) {
        NSLog(@"Unable to configure LocalSend discovery socket: %s", strerror(errno));
        close(socketFD);
        return;
    }
    unsigned char ttl = 1;
    setsockopt(socketFD, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl));

    self.socketFD = socketFD;
    NSLog(@"LocalSend discovery joined %@:%lu", group, (unsigned long)self.listeningPort);
    self.readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)socketFD, 0, self.queue);
    dispatch_source_set_event_handler(self.readSource, ^{
        if (self.socketFD == socketFD) [self receiveAnnouncementsOnSocket:socketFD];
    });
    dispatch_source_set_cancel_handler(self.readSource, ^{
        close(socketFD);
    });
    dispatch_resume(self.readSource);
    [self startIPv6OnInterfaces:interfaces];
}

- (void)startIPv6OnInterfaces:(NSArray<NSDictionary *> *)interfaces {
    int socketFD = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
    if (socketFD < 0) return;

    int enabled = 1;
    int hops = 1;
    struct sockaddr_in6 local = {0};
    local.sin6_len = sizeof(local);
    local.sin6_family = AF_INET6;
    local.sin6_port = htons((uint16_t)self.listeningPort);
    setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
    setsockopt(socketFD, SOL_SOCKET, SO_REUSEPORT, &enabled, sizeof(enabled));
    setsockopt(socketFD, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, sizeof(hops));
    if (setsockopt(socketFD, IPPROTO_IPV6, IPV6_V6ONLY, &enabled, sizeof(enabled)) != 0 ||
        setsockopt(socketFD, IPPROTO_IPV6, IPV6_RECVPKTINFO, &enabled, sizeof(enabled)) != 0 ||
        bind(socketFD, (struct sockaddr *)&local, sizeof(local)) != 0 ||
        fcntl(socketFD, F_SETFL, O_NONBLOCK) != 0) {
        NSLog(@"Unable to start IPv6 LocalSend discovery: %s", strerror(errno));
        close(socketFD);
        return;
    }

    struct ipv6_mreq membership = {0};
    inet_pton(AF_INET6, LSIPv6MulticastGroup, &membership.ipv6mr_multiaddr);
    NSMutableArray<NSNumber *> *joined = [NSMutableArray array];
    for (NSDictionary *interface in interfaces) {
        NSString *name = interface[@"name"];
        if (![self.allowedInterfaceNames containsObject:name]) continue;
        BOOL hasIPv6 = NO;
        for (NSString *address in interface[@"addresses"]) {
            if ([address containsString:@":"]) { hasIPv6 = YES; break; }
        }
        if (!hasIPv6) continue;
        membership.ipv6mr_interface = if_nametoindex(name.UTF8String);
        if (membership.ipv6mr_interface &&
            setsockopt(socketFD, IPPROTO_IPV6, IPV6_JOIN_GROUP, &membership, sizeof(membership)) == 0) {
            [joined addObject:@(membership.ipv6mr_interface)];
        }
    }
    if (!joined.count) { close(socketFD); return; }
    self.ipv6Interfaces = joined;
    self.ipv6SocketFD = socketFD;
    self.ipv6ReadSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)socketFD, 0, self.queue);
    dispatch_source_set_event_handler(self.ipv6ReadSource, ^{
        if (self.ipv6SocketFD == socketFD) [self receiveAnnouncementsOnSocket:socketFD];
    });
    dispatch_source_set_cancel_handler(self.ipv6ReadSource, ^{ close(socketFD); });
    dispatch_resume(self.ipv6ReadSource);
}

- (void)closeMulticastSockets {
    if (self.readSource) {
        dispatch_source_cancel(self.readSource);
        self.readSource = nil;
        self.socketFD = -1;
    }
    if (self.ipv6ReadSource) {
        dispatch_source_cancel(self.ipv6ReadSource);
        self.ipv6ReadSource = nil;
        self.ipv6SocketFD = -1;
        self.ipv6Interfaces = nil;
    }
}

- (void)stop {
    dispatch_async(self.queue, ^{
        if (self.announceTimer) {
            dispatch_source_cancel(self.announceTimer);
            self.announceTimer = nil;
        }
        [self closeMulticastSockets];
        self.joinedInterfaces = nil;
        self.announcementGeneration++;
        self.probeGeneration++;
        [self.probingEndpoints removeAllObjects];
        [self.endpointChecks removeAllObjects];
        [self.devicesByFingerprint removeAllObjects];
        [self publishDevices];
    });
}

- (void)announce {
    dispatch_async(self.queue, ^{
        if (self.announceTimer) [self sendAnnouncementBurst];
    });
}

- (void)sendAnnouncementBurst {
    [self refreshMulticastInterfaces];
    [self sendAnnouncement:YES];
    NSUInteger generation = ++self.announcementGeneration;
    for (NSNumber *delay in @[@(100), @(500), @(2000)]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_MSEC), self.queue, ^{
            if (self.announcementGeneration == generation) [self sendAnnouncement:YES];
        });
    }
}

- (void)updateDeviceName:(NSString *)deviceName {
    dispatch_async(self.queue, ^{ self.deviceName = [deviceName copy]; [self sendAnnouncement:YES]; });
}

- (void)updateFingerprint:(NSString *)fingerprint {
    dispatch_async(self.queue, ^{
        NSString *oldFingerprint = self.fingerprint.uppercaseString;
        self.fingerprint = [fingerprint copy];
        [self.devicesByFingerprint removeObjectForKey:oldFingerprint];
        [self sendAnnouncement:YES];
    });
}

- (void)rememberRegisteredDevice:(NSDictionary *)info atHost:(NSString *)host {
    dispatch_async(self.queue, ^{ [self storeRegisteredDevice:info atHost:host]; });
}

- (void)storeRegisteredDevice:(NSDictionary *)info atHost:(NSString *)host {
    NSString *fingerprint = [info[@"fingerprint"] isKindOfClass:[NSString class]] ? [info[@"fingerprint"] uppercaseString] : nil;
    if (!host.length || !fingerprint.length ||
        [fingerprint isEqualToString:self.fingerprint.uppercaseString] ||
        [fingerprint isEqualToString:self.settingsStore.httpFingerprint.uppercaseString]) return;
    LSDevice *newDevice = [[LSDevice alloc] initWithAnnouncement:info host:host];
    if (!newDevice.port || newDevice.port > UINT16_MAX ||
        (![newDevice.protocol isEqualToString:@"http"] && ![newDevice.protocol isEqualToString:@"https"])) return;
    LSDevice *oldDevice = self.devicesByFingerprint[fingerprint];
    if ([oldDevice.protocol isEqualToString:@"https"] && [newDevice.protocol isEqualToString:@"http"]) return;
    LSDevice *mergedDevice = [self mergedDevice:newDevice existingDevice:oldDevice outboundStatus:nil inboundObserved:YES];
    self.devicesByFingerprint[fingerprint] = mergedDevice;
    NSString *event = [NSString stringWithFormat:NSLocalizedString(@"%@ · %@ · %@", nil),
                       NSLocalizedString(@"Registered device", nil), mergedDevice.alias, mergedDevice.protocol.uppercaseString];
    [self recordDiscoveryEvent:event host:host fingerprint:fingerprint];
    [self publishDevices];
}

- (void)receiveAnnouncementsOnSocket:(int)socketFD {
    uint8_t buffer[65507];
    while (YES) {
        struct sockaddr_storage sourceAddress = {0};
        struct iovec segment = {buffer, sizeof(buffer)};
        union {
            struct cmsghdr alignment;
            char bytes[CMSG_SPACE(sizeof(struct sockaddr_dl)) + CMSG_SPACE(sizeof(struct in6_pktinfo))];
        } control;
        struct msghdr message = {0};
        message.msg_name = &sourceAddress;
        message.msg_namelen = sizeof(sourceAddress);
        message.msg_iov = &segment;
        message.msg_iovlen = 1;
        message.msg_control = control.bytes;
        message.msg_controllen = sizeof(control.bytes);
        ssize_t length = recvmsg(socketFD, &message, 0);
        if (length < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                return;
            }
            NSLog(@"LocalSend discovery receive failed: %s", strerror(errno));
            return;
        }
        if (message.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) continue;
        unsigned int interfaceIndex = 0;
        for (struct cmsghdr *header = CMSG_FIRSTHDR(&message); header; header = CMSG_NXTHDR(&message, header)) {
            if (header->cmsg_level == IPPROTO_IP && header->cmsg_type == IP_RECVIF &&
                header->cmsg_len >= CMSG_LEN(offsetof(struct sockaddr_dl, sdl_data))) {
                interfaceIndex = ((const struct sockaddr_dl *)CMSG_DATA(header))->sdl_index;
            } else if (header->cmsg_level == IPPROTO_IPV6 && header->cmsg_type == IPV6_PKTINFO &&
                       header->cmsg_len >= CMSG_LEN(sizeof(struct in6_pktinfo))) {
                interfaceIndex = ((const struct in6_pktinfo *)CMSG_DATA(header))->ipi6_ifindex;
            }
        }
        if (![self.settingsStore.interfaceFilterMode isEqualToString:@"all"]) {
            char interfaceName[IF_NAMESIZE];
            if (!if_indextoname(interfaceIndex, interfaceName) ||
                ![self.allowedInterfaceNames containsObject:[NSString stringWithUTF8String:interfaceName]]) continue;
        }
        if (sourceAddress.ss_family == AF_INET6) {
            struct sockaddr_in6 *source = (struct sockaddr_in6 *)&sourceAddress;
            if (IN6_IS_ADDR_LINKLOCAL(&source->sin6_addr) && !source->sin6_scope_id) source->sin6_scope_id = interfaceIndex;
        }

        NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)length];
        id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) {
            continue;
        }

        uint16_t sourcePort = self.listeningPort;
        if (sourceAddress.ss_family == AF_INET) {
            sourcePort = ntohs(((struct sockaddr_in *)&sourceAddress)->sin_port);
        } else if (sourceAddress.ss_family == AF_INET6) {
            sourcePort = ntohs(((struct sockaddr_in6 *)&sourceAddress)->sin6_port);
        }

        NSString *fingerprint = payload[@"fingerprint"];
        NSString *protocolVersion = payload[@"version"];
        NSString *protocol = payload[@"protocol"];
        BOOL legacyAnnouncement = ![protocolVersion isKindOfClass:[NSString class]] &&
            [payload[@"announcement"] isKindOfClass:[NSNumber class]] &&
            [payload[@"alias"] isKindOfClass:[NSString class]];
        if (legacyAnnouncement) {
            NSMutableDictionary *legacyInfo = [payload mutableCopy];
            legacyInfo[@"fingerprint"] = legacyInfo[@"fingerprint"] ?: legacyInfo[@"token"] ?: @"";
            legacyInfo[@"version"] = @"1.0";
            legacyInfo[@"port"] = @(sourcePort ?: self.listeningPort);
            legacyInfo[@"protocol"] = @"http";
            legacyInfo[@"download"] = @NO;
            legacyInfo[@"announce"] = payload[@"announcement"];
            payload = legacyInfo;
            fingerprint = legacyInfo[@"fingerprint"];
            protocolVersion = legacyInfo[@"version"];
            protocol = legacyInfo[@"protocol"];
        }
        BOOL ownFingerprint = [fingerprint isKindOfClass:[NSString class]] &&
            ([fingerprint caseInsensitiveCompare:self.fingerprint] == NSOrderedSame ||
             [fingerprint caseInsensitiveCompare:self.settingsStore.httpFingerprint] == NSOrderedSame);
        if (![fingerprint isKindOfClass:[NSString class]] || fingerprint.length == 0 || ownFingerprint ||
            ![protocolVersion isKindOfClass:[NSString class]] ||
            (![protocolVersion hasPrefix:@"2."] && ![protocolVersion isEqualToString:@"1.0"]) ||
            ![protocol isKindOfClass:[NSString class]]) {
            continue;
        }

        char hostBuffer[NI_MAXHOST];
        if (getnameinfo((struct sockaddr *)&sourceAddress, message.msg_namelen,
                        hostBuffer, sizeof(hostBuffer), NULL, 0, NI_NUMERICHOST) != 0) {
            continue;
        }
        NSString *host = [NSString stringWithUTF8String:hostBuffer];
        if (host.length == 0) continue;

        [self recordDiscoveryEvent:[NSString stringWithFormat:NSLocalizedString(@"Announcement from %@ (%@)", nil), payload[@"alias"] ?: NSLocalizedString(@"LocalSend device", nil), host] host:host];
        if (legacyAnnouncement && [payload[@"announcement"] boolValue] && !self.advertisesHTTPS) {
            NSData *legacyReply = [self legacyAnnouncementData:NO];
            sendto(socketFD, legacyReply.bytes, legacyReply.length, 0,
                   (struct sockaddr *)&sourceAddress, message.msg_namelen);
        }
        LSDevice *announcedDevice = [[LSDevice alloc] initWithAnnouncement:payload host:host];
        [self probeDiscoveredDevice:announcedDevice];
    }
}

- (void)sendAnnouncement:(BOOL)announce {
    if (self.socketFD < 0) return;
    NSData *data = [self announcementData:announce];
    if (!data.length) return;
    [self recordDiscoveryEvent:NSLocalizedString(@"Sent discovery announcement", nil) host:self.listeningMulticastGroup];
    [self sendIPv6Announcement:data];
    NSData *legacyData = self.advertisesHTTPS ? nil : [self legacyAnnouncementData:announce];
    struct sockaddr_in destination = {0};
    destination.sin_len = sizeof(destination);
    destination.sin_family = AF_INET;
    destination.sin_port = htons((uint16_t)self.listeningPort);
    if (inet_pton(AF_INET, self.listeningMulticastGroup.UTF8String, &destination.sin_addr) != 1) return;
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) return;
    for (struct ifaddrs *interface = interfaces; interface != NULL; interface = interface->ifa_next) {
        if (interface->ifa_addr == NULL || interface->ifa_addr->sa_family != AF_INET ||
            (interface->ifa_flags & IFF_UP) == 0 ||
            ![self.allowedInterfaceNames containsObject:[NSString stringWithUTF8String:interface->ifa_name]]) continue;
        struct in_addr outgoingInterface = ((struct sockaddr_in *)interface->ifa_addr)->sin_addr;
        if (setsockopt(self.socketFD, IPPROTO_IP, IP_MULTICAST_IF, &outgoingInterface, sizeof(outgoingInterface)) == 0) {
            sendto(self.socketFD, data.bytes, data.length, 0, (struct sockaddr *)&destination, sizeof(destination));
            if (legacyData.length) sendto(self.socketFD, legacyData.bytes, legacyData.length, 0, (struct sockaddr *)&destination, sizeof(destination));
        }
    }
    freeifaddrs(interfaces);
}

- (NSData *)legacyAnnouncementData:(BOOL)announce {
    NSDictionary *payload = @{
        @"alias": self.deviceName,
        @"deviceModel": self.settingsStore.deviceModel,
        @"deviceType": @"desktop",
        @"fingerprint": self.settingsStore.httpFingerprint,
        @"announcement": @(announce)
    };
    return [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
}

- (NSData *)announcementData:(BOOL)announce {
    NSString *advertisedFingerprint = self.advertisesHTTPS ? self.fingerprint : self.settingsStore.httpFingerprint;
    NSDictionary *payload = @{
        @"alias": self.deviceName,
        @"version": @"2.2",
        @"deviceModel": self.settingsStore.deviceModel,
        @"deviceType": self.settingsStore.deviceType.length > 0 ? self.settingsStore.deviceType : @"desktop",
        @"fingerprint": advertisedFingerprint,
        @"port": @(self.listeningPort),
        @"protocol": self.advertisesHTTPS ? @"https" : @"http",
        @"download": @(self.advertisesDownload),
        @"announce": @(announce)
    };
    return [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
}

- (void)sendIPv6Announcement:(NSData *)data {
    if (self.ipv6SocketFD < 0) return;
    struct sockaddr_in6 destination = {0};
    destination.sin6_len = sizeof(destination);
    destination.sin6_family = AF_INET6;
    destination.sin6_port = htons((uint16_t)self.listeningPort);
    inet_pton(AF_INET6, LSIPv6MulticastGroup, &destination.sin6_addr);
    for (NSNumber *interface in self.ipv6Interfaces) {
        unsigned int index = interface.unsignedIntValue;
        destination.sin6_scope_id = index;
        if (setsockopt(self.ipv6SocketFD, IPPROTO_IPV6, IPV6_MULTICAST_IF, &index, sizeof(index)) == 0) {
            sendto(self.ipv6SocketFD, data.bytes, data.length, 0, (struct sockaddr *)&destination, sizeof(destination));
        }
    }
}

- (void)removeExpiredDevices {
    NSDate *expirationDate = [NSDate dateWithTimeIntervalSinceNow:-LSDeviceExpiration];
    for (NSString *key in self.endpointChecks.allKeys) {
        if ([self.endpointChecks[key] compare:expirationDate] == NSOrderedAscending)
            [self.endpointChecks removeObjectForKey:key];
    }
    BOOL removedDevice = NO;
    NSArray<NSString *> *fingerprints = [self.devicesByFingerprint.allKeys copy];
    for (NSString *fingerprint in fingerprints) {
        if ([self.devicesByFingerprint[fingerprint].lastSeen compare:expirationDate] == NSOrderedAscending) {
            [self.devicesByFingerprint removeObjectForKey:fingerprint];
            removedDevice = YES;
        }
    }
    if (removedDevice) [self publishDevices];
}

- (void)publishDevices {
    NSArray<LSDevice *> *devices = [self.devicesByFingerprint.allValues sortedArrayUsingComparator:^NSComparisonResult(LSDevice *left, LSDevice *right) {
        return [left.alias localizedStandardCompare:right.alias];
    }];
    id<LSDiscoveryServiceDelegate> delegate = self.delegate;
    if (delegate) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate discoveryService:self didUpdateDevices:devices];
        });
    }
}

@end
