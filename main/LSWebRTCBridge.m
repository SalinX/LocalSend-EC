#import "LSWebRTCBridge.h"
#import "LSSettingsStore.h"

@interface LSWebRTCBridge ()
@property (nonatomic, strong) LSSettingsStore *settings;
@property (nonatomic, strong) NSTask *task;
@property (nonatomic, strong) NSFileHandle *input;
@property (nonatomic, strong) NSFileHandle *output;
@property (nonatomic, strong) NSMutableData *pending;
@end

@implementation LSWebRTCBridge

- (NSArray<NSString *> *)trustedKeys {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSDictionary *favorite in self.settings.favorites) {
        NSString *key = favorite[@"publicKey"];
        if ([favorite[@"paired"] boolValue] && key.length) [keys addObject:key];
    }
    return keys;
}

- (void)updateTrustedDevices {
    [self sendCommand:@{@"action": @"trust", @"publicKeys": [self trustedKeys]}];
}

- (instancetype)initWithSettings:(LSSettingsStore *)settings {
    self = [super init];
    if (self) _settings = settings;
    return self;
}

- (void)start {
    if (!self.settings.webRTCEnabled || self.task) return;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"localsend-webrtc" ofType:nil];
    if (!path.length) {
        if (self.eventHandler) self.eventHandler(@{@"event": @"error", @"error": NSLocalizedString(@"WebRTC helper is unavailable.", nil)});
        return;
    }
    NSString *directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/LocalSend"];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES
                                                   attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
        if (self.eventHandler) self.eventHandler(@{@"event": @"error", @"error": error.localizedDescription});
        return;
    }
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = path;
    NSPipe *commandPipe = [NSPipe pipe];
    NSPipe *eventPipe = [NSPipe pipe];
    task.standardInput = commandPipe;
    task.standardOutput = eventPipe;
    self.input = commandPipe.fileHandleForWriting;
    self.output = eventPipe.fileHandleForReading;
    self.pending = [NSMutableData data];
    self.task = task;
    __weak typeof(self) weakSelf = self;
    self.output.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = [handle availableData];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (handle != weakSelf.output) return;
            if (!data.length) { [weakSelf stop]; return; }
            [weakSelf consumeData:data];
        });
    };
    task.terminationHandler = ^(NSTask *finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished == weakSelf.task) [weakSelf stop];
        });
    };
    @try {
        [task launch];
        [self sendCommand:@{
            @"action": @"start", @"alias": self.settings.deviceName, @"deviceType": self.settings.deviceType,
            @"deviceModel": self.settings.deviceModel,
            @"interfaceFilterMode": self.settings.interfaceFilterMode,
            @"interfaceFilters": self.settings.interfaceFilters,
            @"discoveryTimeout": @(self.settings.discoveryTimeout),
            @"signaling": self.settings.signalingServer, @"stun": self.settings.stunServer.length ? @[self.settings.stunServer] : @[],
            @"keyPath": [directory stringByAppendingPathComponent:@"webrtc-ed25519.key"],
            @"publicKeys": [self trustedKeys],
            @"receivePIN": self.settings.receivePIN ?: @""
        }];
    } @catch (NSException *exception) {
        [self stop];
        if (self.eventHandler) self.eventHandler(@{@"event": @"error", @"error": exception.reason ?: NSLocalizedString(@"WebRTC could not start.", nil)});
    }
}

- (void)sendCommand:(NSDictionary *)command {
    if (!self.input) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:command options:0 error:nil];
    if (!json) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    @try { [self.input writeData:line]; }
    @catch (NSException *exception) { [self stop]; }
}

- (void)consumeData:(NSData *)data {
    [self.pending appendData:data];
    NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    while (self.pending.length) {
        NSRange end = [self.pending rangeOfData:newline options:0 range:NSMakeRange(0, self.pending.length)];
        if (end.location == NSNotFound) {
            if (self.pending.length > 16 * 1024 * 1024) [self stop];
            break;
        }
        NSData *line = [self.pending subdataWithRange:NSMakeRange(0, end.location)];
        [self.pending replaceBytesInRange:NSMakeRange(0, end.location + 1) withBytes:NULL length:0];
        id event = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
        if ([event isKindOfClass:[NSDictionary class]] && self.eventHandler) self.eventHandler(event);
    }
}

- (void)stop {
    if (!self.task) return;
    self.output.readabilityHandler = nil;
    self.task.terminationHandler = nil;
    [self.input closeFile];
    [self.output closeFile];
    if (self.task.running) [self.task terminate];
    self.task = nil;
    self.input = nil;
    self.output = nil;
    self.pending = nil;
    if (self.eventHandler) self.eventHandler(@{@"event": @"disconnected"});
}

@end
