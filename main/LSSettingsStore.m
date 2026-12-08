#import "LSSettingsStore.h"
#import <ifaddrs.h>
#import <net/if.h>
#import <netdb.h>

static NSString * const LSSettingsDefaultsKey = @"org.localsend.ec.settings.v1";

@interface LSSettingsStore ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *values;
@end

@implementation LSSettingsStore

+ (instancetype)sharedStore {
    static LSSettingsStore *store;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [[LSSettingsStore alloc] init];
    });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:LSSettingsDefaultsKey];
        _values = stored ? [stored mutableCopy] : [NSMutableDictionary dictionary];

        NSString *systemName = [[NSHost currentHost] localizedName];
        if (systemName.length == 0) {
            systemName = @"Mac";
        }
        [self setDefault:systemName forKey:@"deviceName"];
        [self setDefault:[[NSUUID UUID].UUIDString lowercaseString] forKey:@"httpFingerprint"];
        [self setDefault:@53317 forKey:@"port"];
        [self setDefault:@53318 forKey:@"webPort"];
        [self setDefault:@YES forKey:@"encryptionEnabled"];
        [self setDefault:[NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"] forKey:@"destination"];
        [self setDefault:@NO forKey:@"quickSave"];
        [self setDefault:@NO forKey:@"quickSaveFromFavorites"];
        [self setDefault:@YES forKey:@"saveHistory"];
        [self setDefault:@YES forKey:@"verifyChecksums"];
        [self setDefault:@NO forKey:@"createChecksums"];
        [self setDefault:@YES forKey:@"autoFinish"];
        [self setDefault:@YES forKey:@"sendMode"];
        [self setDefault:@NO forKey:@"minimizeToDock"];
        [self setDefault:@YES forKey:@"saveWindowPlacement"];
        [self setDefault:@NO forKey:@"alwaysOnTop"];
        [_values removeObjectForKey:@"darkAppearance"];
        [self setDefault:@"Teal" forKey:@"accentName"];
        [self setDefault:@"disabled" forKey:@"webMode"];
        [self setDefault:@NO forKey:@"shareViaLinkAutoAccept"];
        [self setDefault:@NO forKey:@"receiveViaLinkAutoAccept"];
        [self setDefault:@"desktop" forKey:@"deviceType"];
        [self setDefault:@"Mac" forKey:@"deviceModel"];
        [self setDefault:@"224.0.0.167" forKey:@"multicastGroup"];
        [self setDefault:@500 forKey:@"discoveryTimeout"];
        [self setDefault:@"all" forKey:@"interfaceFilterMode"];
        [self setDefault:@[] forKey:@"interfaceFilters"];
        [self setDefault:@NO forKey:@"webRTCEnabled"];
        [self setDefault:@"wss://public.localsend.org/v1/ws" forKey:@"signalingServer"];
        [self setDefault:@"stun:stun.localsend.org:3478" forKey:@"stunServer"];
        [self setDefault:@[] forKey:@"favorites"];
        [self setDefault:@[] forKey:@"history"];
        if ([self.values[@"quickSave"] boolValue] && [self.values[@"quickSaveFromFavorites"] boolValue]) {
            self.values[@"quickSaveFromFavorites"] = @NO;
        }
        [self save];
    }
    return self;
}

- (void)setDefault:(id)value forKey:(NSString *)key {
    if (self.values[key] == nil) {
        self.values[key] = value;
    }
}

- (id)valueForKey:(NSString *)key {
    @synchronized (self) { return self.values[key]; }
}

- (void)setValue:(id)value forKey:(NSString *)key {
    @synchronized (self) {
        if (value) self.values[key] = value;
        else [self.values removeObjectForKey:key];
        [self save];
    }
}

- (NSString *)deviceName { return [self valueForKey:@"deviceName"]; }
- (void)setDeviceName:(NSString *)value { [self setValue:value forKey:@"deviceName"]; }
- (NSString *)httpFingerprint { return [self valueForKey:@"httpFingerprint"]; }
- (void)setHttpFingerprint:(NSString *)value { [self setValue:value forKey:@"httpFingerprint"]; }
- (NSString *)deviceModel { return [self valueForKey:@"deviceModel"]; }
- (void)setDeviceModel:(NSString *)value { [self setValue:value forKey:@"deviceModel"]; }
- (NSString *)multicastGroup { return [self valueForKey:@"multicastGroup"]; }
- (void)setMulticastGroup:(NSString *)value { [self setValue:value forKey:@"multicastGroup"]; }
- (NSUInteger)discoveryTimeout { return [[self valueForKey:@"discoveryTimeout"] unsignedIntegerValue]; }
- (void)setDiscoveryTimeout:(NSUInteger)value { [self setValue:@(value) forKey:@"discoveryTimeout"]; }
- (NSUInteger)port {
    id stored = [self valueForKey:@"port"];
    if ([stored isKindOfClass:[NSNumber class]]) return [stored unsignedIntegerValue];
    if (![stored isKindOfClass:[NSString class]]) return 53317;
    NSScanner *scanner = [NSScanner scannerWithString:stored];
    unsigned long long parsed = 0;
    if (![scanner scanUnsignedLongLong:&parsed] || !scanner.isAtEnd || parsed == 0 || parsed > UINT16_MAX) return 53317;
    return (NSUInteger)parsed;
}
- (void)setPort:(NSUInteger)value { [self setValue:@(value) forKey:@"port"]; }
- (NSUInteger)webPort {
    id stored = [self valueForKey:@"webPort"];
    if ([stored isKindOfClass:[NSNumber class]]) return [stored unsignedIntegerValue];
    if (![stored isKindOfClass:[NSString class]]) return self.port == 65535 ? 53318 : self.port + 1;
    NSScanner *scanner = [NSScanner scannerWithString:stored];
    unsigned long long parsed = 0;
    if (![scanner scanUnsignedLongLong:&parsed] || !scanner.isAtEnd || parsed == 0 || parsed > UINT16_MAX) return self.port == 65535 ? 53318 : self.port + 1;
    return (NSUInteger)parsed;
}
- (void)setWebPort:(NSUInteger)value { [self setValue:@(value) forKey:@"webPort"]; }
- (BOOL)encryptionEnabled { return [[self valueForKey:@"encryptionEnabled"] boolValue]; }
- (BOOL)usesHTTPS { return self.encryptionEnabled; }
- (BOOL)usesWebHTTPS { return ![self.webMode isEqualToString:@"disabled"] && self.webEncryptionEnabled; }
- (BOOL)webEncryptionEnabled { return [[self valueForKey:@"webEncryptionEnabled"] boolValue]; }
- (void)setWebEncryptionEnabled:(BOOL)value { [self setValue:@(value) forKey:@"webEncryptionEnabled"]; }
- (void)setEncryptionEnabled:(BOOL)value { [self setValue:@(value) forKey:@"encryptionEnabled"]; }
- (NSString *)destination { return [self valueForKey:@"destination"]; }
- (void)setDestination:(NSString *)value { [self setValue:value forKey:@"destination"]; }
- (NSString *)receivePIN { return [self valueForKey:@"receivePIN"]; }
- (void)setReceivePIN:(NSString *)value { [self setValue:value forKey:@"receivePIN"]; }
- (NSString *)sendPIN { return [self valueForKey:@"sendPIN"]; }
- (void)setSendPIN:(NSString *)value { [self setValue:value forKey:@"sendPIN"]; }
- (BOOL)quickSave { return [[self valueForKey:@"quickSave"] boolValue]; }
- (void)setQuickSave:(BOOL)value { [self setValue:@(value) forKey:@"quickSave"]; }
- (BOOL)quickSaveFromFavorites { return [[self valueForKey:@"quickSaveFromFavorites"] boolValue]; }
- (void)setQuickSaveFromFavorites:(BOOL)value { [self setValue:@(value) forKey:@"quickSaveFromFavorites"]; }
- (BOOL)saveHistory { return [[self valueForKey:@"saveHistory"] boolValue]; }
- (void)setSaveHistory:(BOOL)value { [self setValue:@(value) forKey:@"saveHistory"]; }
- (BOOL)verifyChecksums { return [[self valueForKey:@"verifyChecksums"] boolValue]; }
- (void)setVerifyChecksums:(BOOL)value { [self setValue:@(value) forKey:@"verifyChecksums"]; }
- (BOOL)createChecksums { return [[self valueForKey:@"createChecksums"] boolValue]; }
- (void)setCreateChecksums:(BOOL)value { [self setValue:@(value) forKey:@"createChecksums"]; }
- (BOOL)autoFinish { return [[self valueForKey:@"autoFinish"] boolValue]; }
- (void)setAutoFinish:(BOOL)value { [self setValue:@(value) forKey:@"autoFinish"]; }
- (BOOL)sendMode { return [[self valueForKey:@"sendMode"] boolValue]; }
- (void)setSendMode:(BOOL)value { [self setValue:@(value) forKey:@"sendMode"]; }
- (BOOL)minimizeToDock { return [[self valueForKey:@"minimizeToDock"] boolValue]; }
- (void)setMinimizeToDock:(BOOL)value { [self setValue:@(value) forKey:@"minimizeToDock"]; }
- (BOOL)startAtLogin { return [[self valueForKey:@"startAtLogin"] boolValue]; }
- (void)setStartAtLogin:(BOOL)value { [self setValue:@(value) forKey:@"startAtLogin"]; }
- (BOOL)startHidden { return [[self valueForKey:@"startHidden"] boolValue]; }
- (void)setStartHidden:(BOOL)value { [self setValue:@(value) forKey:@"startHidden"]; }
- (BOOL)saveWindowPlacement { return [[self valueForKey:@"saveWindowPlacement"] boolValue]; }
- (void)setSaveWindowPlacement:(BOOL)value { [self setValue:@(value) forKey:@"saveWindowPlacement"]; }
- (BOOL)alwaysOnTop { return [[self valueForKey:@"alwaysOnTop"] boolValue]; }
- (void)setAlwaysOnTop:(BOOL)value { [self setValue:@(value) forKey:@"alwaysOnTop"]; }
- (NSString *)accentName { return [self valueForKey:@"accentName"]; }
- (void)setAccentName:(NSString *)value { [self setValue:value forKey:@"accentName"]; }
- (NSString *)webMode { return [self valueForKey:@"webMode"]; }
- (void)setWebMode:(NSString *)value { [self setValue:value forKey:@"webMode"]; }
- (NSString *)webPIN { return [self valueForKey:@"webPIN"]; }
- (void)setWebPIN:(NSString *)value { [self setValue:value forKey:@"webPIN"]; }
- (BOOL)shareViaLinkAutoAccept { return [[self valueForKey:@"shareViaLinkAutoAccept"] boolValue]; }
- (void)setShareViaLinkAutoAccept:(BOOL)value { [self setValue:@(value) forKey:@"shareViaLinkAutoAccept"]; }
- (BOOL)receiveViaLinkAutoAccept { return [[self valueForKey:@"receiveViaLinkAutoAccept"] boolValue]; }
- (void)setReceiveViaLinkAutoAccept:(BOOL)value { [self setValue:@(value) forKey:@"receiveViaLinkAutoAccept"]; }
- (NSString *)deviceType { return [self valueForKey:@"deviceType"]; }
- (void)setDeviceType:(NSString *)value { [self setValue:value forKey:@"deviceType"]; }
- (NSString *)interfaceFilterMode { return [self valueForKey:@"interfaceFilterMode"]; }
- (void)setInterfaceFilterMode:(NSString *)value { [self setValue:[value copy] forKey:@"interfaceFilterMode"]; }
- (NSArray<NSString *> *)interfaceFilters { return [self valueForKey:@"interfaceFilters"]; }
- (void)setInterfaceFilters:(NSArray<NSString *> *)value { [self setValue:[value copy] forKey:@"interfaceFilters"]; }
- (BOOL)webRTCEnabled { return [[self valueForKey:@"webRTCEnabled"] boolValue]; }
- (void)setWebRTCEnabled:(BOOL)value { [self setValue:@(value) forKey:@"webRTCEnabled"]; }
- (NSString *)signalingServer { return [self valueForKey:@"signalingServer"]; }
- (void)setSignalingServer:(NSString *)value { [self setValue:value forKey:@"signalingServer"]; }
- (NSString *)stunServer { return [self valueForKey:@"stunServer"]; }
- (void)setStunServer:(NSString *)value { [self setValue:value forKey:@"stunServer"]; }
- (NSArray<NSDictionary<NSString *,id> *> *)favorites { return [self valueForKey:@"favorites"]; }
- (void)setFavorites:(NSArray<NSDictionary<NSString *,id> *> *)value { [self setValue:value forKey:@"favorites"]; }
- (NSArray<NSDictionary<NSString *,id> *> *)history { return [self valueForKey:@"history"]; }
- (void)setHistory:(NSArray<NSDictionary<NSString *,id> *> *)value { [self setValue:value forKey:@"history"]; }

- (void)save {
    @synchronized (self) {
        [[NSUserDefaults standardUserDefaults] setObject:self.values forKey:LSSettingsDefaultsKey];
    }
}

- (BOOL)allowsInterfaceNamed:(NSString *)name addresses:(NSArray<NSString *> *)addresses {
    NSString *mode = self.interfaceFilterMode;
    BOOL allowList = [mode isEqualToString:@"allow"];
    if (!allowList && ![mode isEqualToString:@"block"]) return YES;
    NSMutableArray *candidates = [addresses mutableCopy];
    [candidates addObject:name];
    for (NSString *filter in self.interfaceFilters) {
        NSString *pattern = [NSRegularExpression escapedPatternForString:filter];
        pattern = [pattern stringByReplacingOccurrencesOfString:@"\\*" withString:@"[^.]*"];
        NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"^%@$", pattern]
                                                                                     options:NSRegularExpressionCaseInsensitive error:nil];
        for (NSString *candidate in candidates) {
            if ([expression numberOfMatchesInString:candidate options:0 range:NSMakeRange(0, candidate.length)]) return allowList;
        }
    }
    return !allowList;
}

- (NSArray<NSDictionary *> *)activeNetworkInterfaces {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) return @[];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *addresses = [NSMutableDictionary dictionary];
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_addr || !(item->ifa_flags & IFF_UP) || (item->ifa_flags & IFF_LOOPBACK)) continue;
        sa_family_t family = item->ifa_addr->sa_family;
        if (family != AF_INET && family != AF_INET6) continue;
        char text[NI_MAXHOST];
        if (getnameinfo(item->ifa_addr, item->ifa_addr->sa_len, text, sizeof(text), NULL, 0, NI_NUMERICHOST) != 0) continue;
        NSString *name = [NSString stringWithUTF8String:item->ifa_name];
        if (!addresses[name]) addresses[name] = [NSMutableArray array];
        [addresses[name] addObject:[NSString stringWithUTF8String:text]];
    }
    freeifaddrs(interfaces);
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *name in [addresses.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        [result addObject:@{@"name": name, @"addresses": [addresses[name] sortedArrayUsingSelector:@selector(compare:)]}];
    }
    return result;
}

- (void)addHistoryEntry:(NSDictionary<NSString *,id> *)entry {
    NSMutableArray *items = [self.history mutableCopy];
    [items insertObject:entry atIndex:0];
    if (items.count > 1000) {
        [items removeObjectsInRange:NSMakeRange(1000, items.count - 1000)];
    }
    self.history = items;
}

@end
