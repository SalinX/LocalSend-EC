#import "LSHTTPServer.h"
#import "LSIdentityManager.h"
#import "LSSettingsStore.h"
#import "LSDevice.h"
#import "LSHTTPClient.h"
#import "GCDAsyncSocket.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonCrypto.h>
#import <limits.h>
#import <stdlib.h>
#import <CoreServices/CoreServices.h>

static const long LSHTTPHeaderTag = 1;
static const long LSHTTPBodyTag = 2;
static const long LSHTTPResponseTag = 3;
static const long LSHTTPChunkSizeTag = 4;
static const long LSHTTPChunkTerminatorTag = 5;
static const long LSHTTPChunkTrailerTag = 6;
static const long LSHTTPDownloadChunkTag = 7;
static const NSUInteger LSHTTPMaximumJSONBody = 1024 * 1024;
static const NSUInteger LSHTTPTransferChunkSize = 128 * 1024;
static const NSUInteger LSHTTPMaximumConcurrentConnections = 64;
static const NSUInteger LSHTTPMaximumConnectionsPerHost = 8;
static NSData *LSHTTPLineTerminator(void) {
    return [@"\r\n" dataUsingEncoding:NSASCIIStringEncoding];
}

@interface LSHTTPConnectionState : NSObject {
@public
    CC_SHA256_CTX checksumContext;
}
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *target;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *remoteHost;
@property (nonatomic, copy) NSString *clientFingerprint;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic, strong) NSMutableData *body;
@property (nonatomic, assign) unsigned long long remainingBody;
@property (nonatomic, assign) unsigned long long remainingChunkBytes;
@property (nonatomic, assign) unsigned long long totalBodyBytes;
@property (nonatomic, assign) BOOL isFileUpload;
@property (nonatomic, assign) BOOL isFileDownload;
@property (nonatomic, assign) BOOL isChunked;
@property (nonatomic, strong) NSFileHandle *fileHandle;
@property (nonatomic, strong) NSURL *destinationURL;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *browserRequestID;
@property (nonatomic, copy) NSString *fileID;
@property (nonatomic, copy) NSString *expectedChecksum;
@property (nonatomic, strong) NSDictionary *fileInfo;
@end

@implementation LSHTTPConnectionState
@end

@interface LSHTTPServer () <GCDAsyncSocketDelegate>
@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, strong) LSIdentityManager *identityManager;
@property (nonatomic, strong) LSSettingsStore *settingsStore;
@property (nonatomic, strong) dispatch_queue_t delegateQueue;
@property (nonatomic, strong) GCDAsyncSocket *listener;
@property (nonatomic, strong) GCDAsyncSocket *webListener;
@property (nonatomic, strong) NSMutableSet<GCDAsyncSocket *> *connections;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, LSHTTPConnectionState *> *states;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *sessions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *pendingPrepareByHost;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *downloadSessions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *webPINAttempts;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *httpLogs;
@property (nonatomic, copy) NSString *pendingIncomingSessionID;
@property (atomic) NSUInteger activePort;
@property (atomic) BOOL activeHTTPS;
@property (atomic) BOOL activeWebHTTPS;
@property (atomic, copy) NSString *activeWebMode;
@property (nonatomic, copy) NSArray<NSURL *> *sharedFilesForDownload;
- (void)respondToSocket:(GCDAsyncSocket *)socket status:(NSInteger)status reason:(NSString *)reason contentType:(NSString *)contentType body:(NSData *)body;
@end

@implementation LSHTTPServer

- (instancetype)initWithDeviceName:(NSString *)deviceName identityManager:(LSIdentityManager *)identityManager settingsStore:(LSSettingsStore *)settingsStore {
    self = [super init];
    if (self) {
        _deviceName = [deviceName copy];
        _identityManager = identityManager;
        _settingsStore = settingsStore;
        _delegateQueue = dispatch_queue_create("org.localsend.http-server", DISPATCH_QUEUE_SERIAL);
        _connections = [NSMutableSet set];
        _states = [NSMutableDictionary dictionary];
        _sessions = [NSMutableDictionary dictionary];
        _pendingPrepareByHost = [NSMutableDictionary dictionary];
        _downloadSessions = [NSMutableDictionary dictionary];
        _webPINAttempts = [NSMutableDictionary dictionary];
        _httpLogs = [NSMutableArray array];
    }
    return self;
}

- (BOOL)start:(NSError **)error {
    if (self.listener != nil) return YES;
    self.activePort = self.settingsStore.port;
    self.activeHTTPS = self.settingsStore.usesHTTPS;
    self.activeWebHTTPS = self.settingsStore.usesWebHTTPS;
    self.activeWebMode = self.settingsStore.webMode;
    if ((self.activeHTTPS || self.activeWebHTTPS) &&
        (self.identityManager.identity == NULL || self.identityManager.certificateData.length == 0)) {
        if (error) {
            *error = [NSError errorWithDomain:@"org.localsend.server" code:1 userInfo:@{NSLocalizedDescriptionKey: @"The LocalSend TLS identity is not ready."}];
        }
        return NO;
    }
    GCDAsyncSocket *listener = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:self.delegateQueue];
    self.listener = listener;
    NSError *socketError = nil;
    if (![listener acceptOnPort:(uint16_t)self.activePort error:&socketError]) {
        self.listener = nil;
        if (error) {
            *error = socketError;
        }
        return NO;
    }
    if ([self.activeWebMode isEqualToString:@"disabled"]) return YES;
    if (self.settingsStore.webPort == self.activePort) {
        [listener disconnect];
        self.listener = nil;
        if (error) *error = [NSError errorWithDomain:@"org.localsend.server" code:2
            userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"The browser port must differ from the LocalSend port.", nil)}];
        return NO;
    }
    GCDAsyncSocket *webListener = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:self.delegateQueue];
    if (![webListener acceptOnPort:(uint16_t)self.settingsStore.webPort error:&socketError]) {
        [listener disconnect];
        self.listener = nil;
        if (error) *error = socketError;
        return NO;
    }
    self.webListener = webListener;
    return YES;
}

- (void)stop {
    dispatch_sync(self.delegateQueue, ^{
        [self publishWithdrawnRequest:self.pendingIncomingSessionID];
        [self.listener disconnect];
        self.listener = nil;
        [self.webListener disconnect];
        self.webListener = nil;
        for (NSString *sessionID in self.sessions.allKeys) {
            [self endSession:sessionID state:LSReceiveStateCancelled];
        }
        for (GCDAsyncSocket *socket in self.connections) {
            LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
            [self publishWithdrawnRequest:state.browserRequestID];
            if (state.isFileDownload) [state.fileHandle closeFile];
            [socket disconnect];
        }
        [self.connections removeAllObjects];
        [self.states removeAllObjects];
        [self.pendingPrepareByHost removeAllObjects];
        [self.downloadSessions removeAllObjects];
        self.pendingIncomingSessionID = nil;
        [self.webPINAttempts removeAllObjects];
    });
}

- (void)publishSession:(NSString *)sessionID state:(LSReceiveState)state {
    NSDictionary *session = self.sessions[sessionID];
    id<LSHTTPServerDelegate> delegate = self.delegate;
    if (!session || ![delegate respondsToSelector:@selector(httpServer:didUpdateReceiveSession:senderInfo:files:receivedBytesByFile:completedFiles:destination:state:)]) return;
    NSDictionary *sender = session[@"senderInfo"];
    NSDictionary *files = session[@"files"];
    NSDictionary *received = [session[@"receivedBytes"] copy];
    NSSet *completed = [session[@"completedFiles"] copy];
    NSString *destination = session[@"destination"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate httpServer:self didUpdateReceiveSession:sessionID senderInfo:sender files:files
            receivedBytesByFile:received completedFiles:completed destination:destination state:state];
    });
}

- (void)endSession:(NSString *)sessionID state:(LSReceiveState)state {
    if (!self.sessions[sessionID]) return;
    [self publishSession:sessionID state:state];
    for (GCDAsyncSocket *connection in self.connections) {
        LSHTTPConnectionState *upload = self.states[[self keyForSocket:connection]];
        if (upload.fileHandle && upload.isFileUpload && [upload.sessionID isEqualToString:sessionID]) {
            [self removePartialFileForState:upload];
            [connection disconnect];
        }
    }
    [self.sessions removeObjectForKey:sessionID];
}

- (void)checkTimeoutForSession:(NSString *)sessionID after:(NSTimeInterval)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.delegateQueue, ^{
        NSDictionary *session = self.sessions[sessionID];
        if (!session) return;
        NSTimeInterval remaining = 120.0 + [session[@"lastActivity"] timeIntervalSinceNow];
        if (remaining > 0) [self checkTimeoutForSession:sessionID after:remaining];
        else [self endSession:sessionID state:LSReceiveStateFailed];
    });
}

- (void)cancelReceiveSession:(NSString *)sessionID {
    dispatch_async(self.delegateQueue, ^{
        NSDictionary *session = self.sessions[sessionID];
        if (!session) return;
        NSDictionary *sender = session[@"senderInfo"];
        NSString *host = session[@"remoteHost"];
        NSString *fingerprint = session[@"remoteFingerprint"];
        BOOL encrypted = [session[@"encrypted"] boolValue];
        NSUInteger port = [sender[@"port"] isKindOfClass:[NSNumber class]] ? [sender[@"port"] unsignedIntegerValue] : 0;
        [self endSession:sessionID state:LSReceiveStateCancelled];
        if (!host.length || port == 0 || port > UINT16_MAX ||
            (encrypted && !fingerprint.length)) return;
        LSDevice *peer = [[LSDevice alloc] initWithAnnouncement:@{
            @"alias": sender[@"alias"] ?: @"LocalSend device",
            @"version": sender[@"version"] ?: @"2.2",
            @"deviceType": sender[@"deviceType"] ?: @"desktop",
            @"port": @(port), @"protocol": encrypted ? @"https" : @"http", @"fingerprint": fingerprint ?: @""
        } host:host];
        dispatch_async(dispatch_get_main_queue(), ^{
            LSHTTPClient *client = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager
                                                                   deviceName:self.deviceName settingsStore:self.settingsStore];
            [client notifyDevice:peer ofCancelledSession:sessionID];
        });
    });
}

- (void)updateDeviceName:(NSString *)deviceName {
    self.deviceName = [deviceName copy];
}

- (BOOL)isRunning { return self.listener != nil && !self.listener.isDisconnected; }

- (void)setSharedFiles:(NSArray<NSURL *> *)files { self.sharedFilesForDownload = [files copy] ?: @[]; }

- (NSArray<NSDictionary<NSString *, id> *> *)httpLogEntries {
    @synchronized (self.httpLogs) { return [self.httpLogs copy]; }
}

- (void)clearHTTPLog {
    @synchronized (self.httpLogs) { [self.httpLogs removeAllObjects]; }
}

- (void)recordHTTPLogForSocket:(GCDAsyncSocket *)socket status:(NSInteger)status {
    LSHTTPConnectionState *request = self.states[[self keyForSocket:socket]];
    if (!request.method.length) return;
    NSDictionary *entry = @{
        @"date": [NSDate date],
        @"host": socket.connectedHost ?: @"",
        @"request": [NSString stringWithFormat:@"%@ %@", request.method, request.path ?: @"/"],
        @"status": @(status)
    };
    @synchronized (self.httpLogs) {
        [self.httpLogs insertObject:entry atIndex:0];
        if (self.httpLogs.count > 500) [self.httpLogs removeLastObject];
    }
}

- (void)socket:(GCDAsyncSocket *)socket didAcceptNewSocket:(GCDAsyncSocket *)newSocket {
    BOOL browserConnection = socket == self.webListener;
    if (socket != self.listener && !browserConnection) { [newSocket disconnect]; return; }
    NSUInteger hostConnections = 0;
    for (GCDAsyncSocket *existing in self.connections) {
        if ([existing.connectedHost isEqualToString:newSocket.connectedHost]) hostConnections++;
    }
    if (self.connections.count >= LSHTTPMaximumConcurrentConnections || hostConnections >= LSHTTPMaximumConnectionsPerHost) {
        NSLog(@"Rejected inbound connection from %@ because its connection limit was reached.", newSocket.connectedHost ?: @"unknown");
        [newSocket disconnect];
        return;
    }
    if (![self.settingsStore.interfaceFilterMode isEqualToString:@"all"]) {
        NSString *host = [[newSocket.localHost componentsSeparatedByString:@"%"] firstObject];
        BOOL allowed = [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"::1"];
        for (NSDictionary *interface in [self.settingsStore activeNetworkInterfaces]) {
            NSArray *addresses = interface[@"addresses"];
            for (NSString *address in addresses) {
                if ([[address componentsSeparatedByString:@"%"].firstObject isEqualToString:host] &&
                    [self.settingsStore allowsInterfaceNamed:interface[@"name"] addresses:addresses]) allowed = YES;
            }
        }
        if (!allowed) { [newSocket disconnect]; return; }
    }
    BOOL encrypted = browserConnection ? self.activeWebHTTPS : self.activeHTTPS;
    NSLog(@"Accepted inbound connection %@ from %@", encrypted ? @"TLS" : @"HTTP", newSocket.connectedHost);
    [newSocket setDelegate:self];
    [newSocket setDelegateQueue:self.delegateQueue];
    [self.connections addObject:newSocket];
    self.states[[self keyForSocket:newSocket]] = [[LSHTTPConnectionState alloc] init];

    if (!encrypted) {
        [self readHeaderFromSocket:newSocket];
        return;
    }

    NSArray *certificates = @[(__bridge id)self.identityManager.identity];
    NSDictionary *tlsSettings = @{
        GCDAsyncSocketSSLIsServer: @YES,
        GCDAsyncSocketSSLCertificates: certificates,
        GCDAsyncSocketSSLClientSideAuthentication: @(browserConnection ? kNeverAuthenticate : kAlwaysAuthenticate),
        GCDAsyncSocketManuallyEvaluateTrust: @(!browserConnection)
    };
    [newSocket startTLS:tlsSettings];
}

- (void)socket:(GCDAsyncSocket *)socket didReceiveTrust:(SecTrustRef)trust completionHandler:(void (^)(BOOL))completionHandler {
    if (trust == NULL || SecTrustGetCertificateCount(trust) == 0) { NSLog(@"Inbound TLS client certificate missing"); completionHandler(NO); return; }
    SecCertificateRef certificate = SecTrustGetCertificateAtIndex(trust, 0);
    if (certificate == NULL) { NSLog(@"Inbound TLS client certificate could not be read"); completionHandler(NO); return; }
    CFArrayRef anchors = CFArrayCreate(kCFAllocatorDefault, (const void **)&certificate, 1, &kCFTypeArrayCallBacks);
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    OSStatus status = SecTrustSetAnchorCertificates(trust, anchors);
    if (status == errSecSuccess) status = SecTrustSetAnchorCertificatesOnly(trust, true);
    if (status == errSecSuccess) status = SecTrustSetPolicies(trust, policy);
    SecTrustResultType trustResult = kSecTrustResultInvalid;
    if (status == errSecSuccess) status = SecTrustEvaluate(trust, &trustResult);
    BOOL trusted = status == errSecSuccess && (trustResult == kSecTrustResultProceed || trustResult == kSecTrustResultUnspecified);
    NSLog(@"Inbound TLS client certificate trust status=%d result=%d", (int)status, (int)trustResult);
    if (policy) CFRelease(policy);
    if (anchors) CFRelease(anchors);
    completionHandler(trusted);
}

- (void)socketDidSecure:(GCDAsyncSocket *)socket {
    NSLog(@"Inbound TLS complete from %@", socket.connectedHost);
    [self readHeaderFromSocket:socket];
}

- (void)socket:(GCDAsyncSocket *)socket didCompleteTLSWithPeerCertificate:(NSData *)certificateData {
    LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
    if (state == nil || certificateData.length == 0) {
        NSLog(@"Inbound TLS peer certificate missing");
        return;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(certificateData.bytes, (CC_LONG)certificateData.length, digest);
    NSMutableString *fingerprint = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [fingerprint appendFormat:@"%02X", digest[index]];
    }
    state.clientFingerprint = fingerprint;
    NSLog(@"Inbound TLS peer fingerprint %@", fingerprint);
}

- (void)socket:(GCDAsyncSocket *)socket didReadData:(NSData *)data withTag:(long)tag {
    LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
    if (state == nil) {
        [socket disconnect];
        return;
    }

    if (tag == LSHTTPHeaderTag) {
        if (![self parseHeaderData:data state:state socket:socket]) {
            return;
        }
        if (state.isChunked) {
            [self readNextBodyChunkFromSocket:socket state:state];
        } else if (state.remainingBody == 0) {
            if (state.isFileUpload) {
                [self finishFileUploadForSocket:socket state:state];
            } else {
                [self handleRequestForSocket:socket state:state];
            }
        } else {
            [self readNextBodyChunkFromSocket:socket state:state];
        }
        return;
    }

    if (tag == LSHTTPChunkSizeTag) {
        [self handleChunkSizeLine:data socket:socket state:state];
        return;
    }

    if (tag == LSHTTPChunkTerminatorTag) {
        if (![data isEqualToData:LSHTTPLineTerminator()]) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
        state.remainingChunkBytes = 0;
        [self readNextBodyChunkFromSocket:socket state:state];
        return;
    }

    if (tag == LSHTTPChunkTrailerTag) {
        if (data.length <= 2) {
            [self finishChunkedRequestForSocket:socket state:state];
        } else {
            [socket readDataToData:LSHTTPLineTerminator() withTimeout:30.0 tag:LSHTTPChunkTrailerTag];
        }
        return;
    }

    if (tag != LSHTTPBodyTag) {
        [socket disconnect];
        return;
    }

    if (state.isChunked) {
        state.remainingChunkBytes -= data.length;
        state.totalBodyBytes += data.length;
    } else {
        state.remainingBody -= data.length;
        state.totalBodyBytes += data.length;
    }
    if (state.isFileUpload) {
        @try {
            [state.fileHandle writeData:data];
        } @catch (NSException *exception) {
            [self removePartialFileForState:state];
            [self endSession:state.sessionID state:LSReceiveStateFailed];
            [self respondToSocket:socket status:500 reason:@"Internal Server Error" body:nil];
            return;
        }
        if (state.expectedChecksum.length > 0) {
            CC_SHA256_Update(&state->checksumContext, data.bytes, (CC_LONG)data.length);
        }
        NSMutableDictionary *session = self.sessions[state.sessionID];
        session[@"lastActivity"] = [NSDate date];
        session[@"receivedBytes"][state.fileID] = @(state.totalBodyBytes);
        if ([session[@"lastActivity"] timeIntervalSinceDate:session[@"lastProgress"]] >= 0.1) {
            session[@"lastProgress"] = session[@"lastActivity"];
            [self publishSession:state.sessionID state:LSReceiveStateActive];
        }
    } else {
        [state.body appendData:data];
    }

    if (state.isChunked && state.remainingChunkBytes == 0) {
        [socket readDataToLength:2 withTimeout:30.0 tag:LSHTTPChunkTerminatorTag];
    } else if (state.isChunked) {
        [self readNextBodyChunkFromSocket:socket state:state];
    } else if (state.remainingBody > 0) {
        [self readNextBodyChunkFromSocket:socket state:state];
    } else if (state.isFileUpload) {
        [self finishFileUploadForSocket:socket state:state];
    } else {
        [self handleRequestForSocket:socket state:state];
    }
}

- (void)socket:(GCDAsyncSocket *)socket didWriteDataWithTag:(long)tag {
    if (tag == LSHTTPResponseTag) {
        LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
        if (state.isFileDownload) {
            [self writeNextDownloadChunkToSocket:socket state:state];
            return;
        }
        [socket disconnect];
    } else if (tag == LSHTTPDownloadChunkTag) {
        LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
        [self writeNextDownloadChunkToSocket:socket state:state];
    }
}

- (void)writeNextDownloadChunkToSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    if (!state.isFileDownload || state.fileHandle == nil) { [socket disconnect]; return; }
    NSData *chunk = [state.fileHandle readDataOfLength:LSHTTPTransferChunkSize];
    if (chunk.length == 0) {
        @try { [state.fileHandle closeFile]; } @catch (NSException *exception) {}
        state.fileHandle = nil;
        [socket disconnect];
        return;
    }
    [socket writeData:chunk withTimeout:120.0 tag:LSHTTPDownloadChunkTag];
}

- (void)socketDidDisconnect:(GCDAsyncSocket *)socket withError:(NSError *)error {
    LSHTTPConnectionState *state = self.states[[self keyForSocket:socket]];
    [self publishWithdrawnRequest:state.browserRequestID];
    if ([self.pendingIncomingSessionID isEqualToString:state.sessionID]) self.pendingIncomingSessionID = nil;
    NSDictionary *pending = state.remoteHost.length ? self.pendingPrepareByHost[state.remoteHost] : nil;
    if ([pending[@"sessionID"] isEqualToString:state.sessionID]) {
        [self.pendingPrepareByHost removeObjectForKey:state.remoteHost];
        [self publishWithdrawnRequest:state.sessionID];
    }
    if (state.fileHandle != nil) {
        [self removePartialFileForState:state];
        if (state.isFileUpload) [self endSession:state.sessionID state:LSReceiveStateFailed];
    }
    [self.states removeObjectForKey:[self keyForSocket:socket]];
    [self.connections removeObject:socket];
}

- (void)publishWithdrawnRequest:(NSString *)requestID {
    id<LSHTTPServerDelegate> delegate = self.delegate;
    if (!requestID.length || ![delegate respondsToSelector:@selector(httpServer:didWithdrawRequest:)]) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [delegate httpServer:self didWithdrawRequest:requestID]; });
}

- (NSValue *)keyForSocket:(GCDAsyncSocket *)socket {
    return [NSValue valueWithPointer:(__bridge const void *)socket];
}

- (void)readHeaderFromSocket:(GCDAsyncSocket *)socket {
    NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    [socket readDataToData:terminator withTimeout:30.0 tag:LSHTTPHeaderTag];
}

- (void)readNextBodyChunkFromSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    if (state.isChunked && state.remainingChunkBytes == 0) {
        [socket readDataToData:LSHTTPLineTerminator() withTimeout:30.0 tag:LSHTTPChunkSizeTag];
        return;
    }
    NSUInteger chunkLength = (NSUInteger)MIN((unsigned long long)LSHTTPTransferChunkSize, state.remainingBody);
    if (state.isChunked) {
        chunkLength = (NSUInteger)MIN((unsigned long long)LSHTTPTransferChunkSize, state.remainingChunkBytes);
    }
    [socket readDataToLength:chunkLength withTimeout:120.0 tag:LSHTTPBodyTag];
}

- (void)handleChunkSizeLine:(NSData *)data socket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    NSString *line = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
    NSString *sizeText = [[line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsSeparatedByString:@";"][0];
    const char *sizeCString = sizeText.UTF8String;
    char *end = NULL;
    unsigned long long chunkSize = strtoull(sizeCString, &end, 16);
    if (sizeCString == NULL || end == sizeCString || end == NULL || *end != '\0') {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return;
    }
    if (chunkSize == 0) {
        [socket readDataToData:LSHTTPLineTerminator() withTimeout:30.0 tag:LSHTTPChunkTrailerTag];
        return;
    }

    if (!state.isFileUpload && (chunkSize > LSHTTPMaximumJSONBody || state.totalBodyBytes > LSHTTPMaximumJSONBody - chunkSize)) {
        [self respondToSocket:socket status:413 reason:@"Payload Too Large" body:nil];
        return;
    }
    if (state.isFileUpload) {
        NSNumber *expectedSize = state.fileInfo[@"size"];
        if (expectedSize != nil && (state.totalBodyBytes > expectedSize.unsignedLongLongValue || chunkSize > expectedSize.unsignedLongLongValue - state.totalBodyBytes)) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
    }
    state.remainingChunkBytes = chunkSize;
    [self readNextBodyChunkFromSocket:socket state:state];
}

- (void)finishChunkedRequestForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    if (state.isFileUpload) {
        NSNumber *expectedSize = state.fileInfo[@"size"];
        if (expectedSize != nil && state.totalBodyBytes != expectedSize.unsignedLongLongValue) {
            [self removePartialFileForState:state];
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
        [self finishFileUploadForSocket:socket state:state];
    } else {
        [self handleRequestForSocket:socket state:state];
    }
}

- (BOOL)parseHeaderData:(NSData *)data state:(LSHTTPConnectionState *)state socket:(GCDAsyncSocket *)socket {
    NSString *headerText = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (headerText.length == 0) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return NO;
    }

    NSArray<NSString *> *lines = [headerText componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *requestParts = lines.firstObject.length > 0 ? [lines.firstObject componentsSeparatedByString:@" "] : @[];
    if (requestParts.count < 2) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return NO;
    }
    state.method = requestParts[0].uppercaseString;
    state.target = requestParts[1];

    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger index = 1; index < lines.count; index++) {
        NSString *line = lines[index];
        if (line.length == 0) {
            continue;
        }
        NSRange separator = [line rangeOfString:@":"];
        if (separator.location == NSNotFound) {
            continue;
        }
        NSString *name = [[line substringToIndex:separator.location] lowercaseString];
        NSString *value = [[line substringFromIndex:separator.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        headers[name] = value;
    }
    state.headers = headers;
    if (state.query == nil) state.query = @{};
    if (headers[@"x-localsend-pin"]) {
        NSMutableDictionary *pinQuery = [state.query mutableCopy];
        pinQuery[@"pin"] = headers[@"x-localsend-pin"];
        state.query = pinQuery;
    }
    state.remoteHost = socket.connectedHost ?: @"";

    NSURLComponents *components = [NSURLComponents componentsWithString:[@"http://localhost" stringByAppendingString:state.target]];
    state.path = components.path ?: @"/";
    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in components.queryItems) {
        if (item.name.length > 0 && item.value != nil) {
            query[item.name] = item.value;
        }
    }
    state.query = query;

    NSString *transferEncoding = headers[@"transfer-encoding"];
    state.isChunked = transferEncoding.length > 0 && [transferEncoding caseInsensitiveCompare:@"chunked"] == NSOrderedSame;
    if (transferEncoding.length > 0 && !state.isChunked && [transferEncoding caseInsensitiveCompare:@"identity"] != NSOrderedSame) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return NO;
    }

    NSString *contentLengthText = headers[@"content-length"] ?: @"0";
    char *end = NULL;
    const char *contentLengthCString = contentLengthText.UTF8String;
    unsigned long long contentLength = strtoull(contentLengthCString, &end, 10);
    if (end == contentLengthCString || (end != NULL && *end != '\0')) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return NO;
    }
    state.remainingBody = state.isChunked ? 0 : contentLength;
    if ([state.method isEqualToString:@"POST"] &&
        ([state.path isEqualToString:@"/api/localsend/v2/upload"] || [state.path isEqualToString:@"/api/localsend/v1/send"])) {
        return [self prepareFileUploadForState:state socket:socket contentLength:contentLength];
    }
    if (!state.isChunked && contentLength > LSHTTPMaximumJSONBody) {
        [self respondToSocket:socket status:413 reason:@"Payload Too Large" body:nil];
        return NO;
    }
    state.body = [NSMutableData dataWithCapacity:(NSUInteger)contentLength];
    return YES;
}

- (BOOL)prepareFileUploadForState:(LSHTTPConnectionState *)state socket:(GCDAsyncSocket *)socket contentLength:(unsigned long long)contentLength {
    NSString *sessionID = state.query[@"sessionId"];
    NSString *fileID = state.query[@"fileId"];
    NSString *token = state.query[@"token"];
    BOOL legacy = [state.path isEqualToString:@"/api/localsend/v1/send"];
    NSMutableDictionary *session = sessionID.length ? self.sessions[sessionID] : nil;
    if (legacy && session == nil && state.remoteHost.length && fileID.length && token.length) {
        for (NSString *candidateID in self.sessions) {
            NSMutableDictionary *candidate = self.sessions[candidateID];
            if ([candidate[@"legacy"] boolValue] && [candidate[@"remoteHost"] isEqualToString:state.remoteHost] &&
                candidate[@"tokens"][fileID] && [candidate[@"tokens"][fileID] isEqualToString:token]) {
                sessionID = candidateID;
                session = candidate;
                break;
            }
        }
    }
    NSDictionary *fileInfo = session[@"files"][fileID];
    NSString *expectedToken = session[@"tokens"][fileID];
    if (session == nil || [session[@"legacy"] boolValue] != legacy || fileInfo == nil || expectedToken.length == 0 || ![expectedToken isEqualToString:token] ||
        ![session[@"remoteHost"] isEqualToString:state.remoteHost] ||
        ([session[@"encrypted"] boolValue] && ![session[@"remoteFingerprint"] isEqualToString:state.clientFingerprint])) {
        [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
        return NO;
    }

    NSMutableSet *uploadingFiles = session[@"uploadingFiles"];
    if ([uploadingFiles containsObject:fileID] || [session[@"completedFiles"] containsObject:fileID]) {
        [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
        return NO;
    }

    NSNumber *expectedSize = fileInfo[@"size"];
    if (!state.isChunked && expectedSize != nil && expectedSize.unsignedLongLongValue != contentLength) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return NO;
    }

    NSURL *destinationURL = [self uniqueDestinationURLForFileName:fileInfo[@"fileName"] destination:session[@"destination"]];
    if (destinationURL == nil || ![[NSFileManager defaultManager] createFileAtPath:destinationURL.path contents:nil attributes:@{NSFilePosixPermissions: @0600}]) {
        [self respondToSocket:socket status:500 reason:@"Internal Server Error" body:nil];
        return NO;
    }

    NSFileHandle *fileHandle = [NSFileHandle fileHandleForWritingAtPath:destinationURL.path];
    if (fileHandle == nil) {
        [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
        [self respondToSocket:socket status:500 reason:@"Internal Server Error" body:nil];
        return NO;
    }

    [uploadingFiles addObject:fileID];
    session[@"lastActivity"] = [NSDate date];
    state.isFileUpload = YES;
    state.fileHandle = fileHandle;
    state.destinationURL = destinationURL;
    state.sessionID = sessionID;
    state.fileID = fileID;
    state.fileInfo = fileInfo;
    state.expectedChecksum = [fileInfo[@"sha256"] isKindOfClass:[NSString class]] ? fileInfo[@"sha256"] : @"";
    if (state.expectedChecksum.length > 0) {
        CC_SHA256_Init(&state->checksumContext);
    }
    return YES;
}

- (void)handleRequestForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    if ([state.method isEqualToString:@"GET"] && [state.path isEqualToString:@"/"]) {
        [self serveWebPageToSocket:socket];
        return;
    }
    if ([state.method isEqualToString:@"GET"] && [state.path isEqualToString:@"/i18n.json"]) {
        [self respondToSocket:socket status:200 reason:@"OK" contentType:@"application/json; charset=utf-8" body:[self webTranslations]];
        return;
    }
    if ([state.method isEqualToString:@"GET"] && [state.path isEqualToString:@"/api/localsend/v2/download"]) {
        [self handleWebDownloadForSocket:socket state:state];
        return;
    }
    if ([state.method isEqualToString:@"GET"] &&
        ([state.path isEqualToString:@"/api/localsend/v1/info"] || [state.path isEqualToString:@"/api/localsend/v2/info"])) {
        if ([state.path isEqualToString:@"/api/localsend/v1/info"] && state.query[@"fingerprint"].length &&
            ([state.query[@"fingerprint"] caseInsensitiveCompare:self.settingsStore.httpFingerprint] == NSOrderedSame ||
             [state.query[@"fingerprint"] caseInsensitiveCompare:self.identityManager.fingerprint ?: @""] == NSOrderedSame)) {
            [self respondToSocket:socket status:404 reason:@"Not Found" body:nil];
            return;
        }
        [self respondWithJSONToSocket:socket status:200 object:[self localInfo]];
        return;
    }
    if ([state.method isEqualToString:@"POST"] && [state.path isEqualToString:@"/api/localsend/v1/register"]) {
        NSDictionary *registration = [NSJSONSerialization JSONObjectWithData:state.body options:0 error:nil];
        if (![registration isKindOfClass:[NSDictionary class]]) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
        NSString *alias = [registration[@"alias"] isKindOfClass:[NSString class]] ? registration[@"alias"] : nil;
        if (!alias.length) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
        NSString *fingerprint = self.activeHTTPS ? state.clientFingerprint :
            ([registration[@"fingerprint"] isKindOfClass:[NSString class]] ? registration[@"fingerprint"] : nil);
        if (!fingerprint.length) {
            [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
            return;
        }
        NSMutableDictionary *device = [@{
            @"alias": alias,
            @"version": @"1.0",
            @"deviceType": [registration[@"deviceType"] isKindOfClass:[NSString class]] ? registration[@"deviceType"] : @"desktop",
            @"deviceModel": [registration[@"deviceModel"] isKindOfClass:[NSString class]] ? registration[@"deviceModel"] : @"",
            @"fingerprint": fingerprint,
            @"port": @(self.activePort),
            @"protocol": self.activeHTTPS ? @"https" : @"http",
            @"download": @NO
        } mutableCopy];
        id<LSHTTPServerDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(httpServer:didRegisterDevice:atHost:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [delegate httpServer:self didRegisterDevice:device atHost:state.remoteHost];
            });
        }
        [self respondWithJSONToSocket:socket status:200 object:[self legacyInfo]];
        return;
    }
    if ([state.method isEqualToString:@"POST"] && [state.path isEqualToString:@"/api/localsend/v1/send-request"]) {
        [self handlePrepareUploadForSocket:socket state:state legacy:YES];
        return;
    }
    if ([state.method isEqualToString:@"POST"] && [state.path isEqualToString:@"/api/localsend/v1/cancel"]) {
        [self handleLegacyCancelFromSocket:socket state:state];
        return;
    }

    if (![state.method isEqualToString:@"POST"]) {
        [self respondToSocket:socket status:404 reason:@"Not Found" body:nil];
        return;
    }

    if ([state.path isEqualToString:@"/api/localsend/v2/register"]) {
        NSDictionary *registration = [NSJSONSerialization JSONObjectWithData:state.body options:0 error:nil];
        if (![registration isKindOfClass:[NSDictionary class]]) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
        NSString *claimedFingerprint = [registration[@"fingerprint"] isKindOfClass:[NSString class]] ? registration[@"fingerprint"] : @"";
        if (!self.activeHTTPS) state.clientFingerprint = claimedFingerprint;
        if (self.activeHTTPS &&
            (state.clientFingerprint.length == 0 || [claimedFingerprint caseInsensitiveCompare:state.clientFingerprint] != NSOrderedSame)) {
            [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
            return;
        }
        id<LSHTTPServerDelegate> delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(httpServer:didRegisterDevice:atHost:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [delegate httpServer:self didRegisterDevice:registration atHost:state.remoteHost];
            });
        }
        [self respondWithJSONToSocket:socket status:200 object:[self localInfo]];
        return;
    }
    if ([state.path isEqualToString:@"/api/localsend/v2/cancel"]) {
        NSString *sessionID = state.query[@"sessionId"];
        if ([self cancelPendingRequestFromState:state sessionID:sessionID legacy:NO]) {
            [self respondToSocket:socket status:200 reason:@"OK" body:nil];
            return;
        }
        NSMutableDictionary *session = sessionID.length ? self.sessions[sessionID] : nil;
        if (session && [session[@"remoteHost"] isEqualToString:state.remoteHost] &&
            (![session[@"encrypted"] boolValue] || [session[@"remoteFingerprint"] isEqualToString:state.clientFingerprint])) {
            [self endSession:sessionID state:LSReceiveStateCancelled];
        } else if (!session && sessionID.length) {
            id<LSHTTPServerDelegate> delegate = self.delegate;
            if ([delegate respondsToSelector:@selector(httpServer:peerAtHost:fingerprint:cancelledSession:)]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [delegate httpServer:self peerAtHost:state.remoteHost fingerprint:state.clientFingerprint cancelledSession:sessionID];
                });
            }
        }
        [self respondToSocket:socket status:200 reason:@"OK" body:nil];
        return;
    }
    if ([state.path isEqualToString:@"/api/localsend/v2/prepare-upload"]) {
        [self handlePrepareUploadForSocket:socket state:state legacy:NO];
        return;
    }
    if ([state.path isEqualToString:@"/api/localsend/v2/prepare-download"]) {
        [self handlePrepareDownloadForSocket:socket state:state];
        return;
    }

    [self respondToSocket:socket status:404 reason:@"Not Found" body:nil];
}

- (void)serveWebPageToSocket:(GCDAsyncSocket *)socket {
    NSString *resource = nil;
    NSInteger status = 200;
    if ([self.activeWebMode isEqualToString:@"download"]) resource = @"download";
    else if ([self.activeWebMode isEqualToString:@"upload"]) resource = @"upload";
    else { resource = @"error-403"; status = 403; }
    NSString *path = [[NSBundle mainBundle] pathForResource:resource ofType:@"html"];
    NSData *body = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (!body) { [self respondToSocket:socket status:500 reason:@"Internal Server Error" body:nil]; return; }
    [self respondToSocket:socket status:status reason:status == 200 ? @"OK" : @"Forbidden" contentType:@"text/html; charset=utf-8" body:body];
}

- (NSData *)webTranslations {
    NSDictionary *translations = @{
        @"waiting": NSLocalizedString(@"Waiting for response…", nil),
        @"enterPin": NSLocalizedString(@"Enter PIN", nil),
        @"invalidPin": NSLocalizedString(@"Invalid PIN", nil),
        @"tooManyAttempts": NSLocalizedString(@"Too many attempts", nil),
        @"rejected": NSLocalizedString(@"Rejected", nil),
        @"uploadRejected": NSLocalizedString(@"The recipient has rejected the request.", nil),
        @"busy": NSLocalizedString(@"The recipient is busy with another request.", nil),
        @"files": NSLocalizedString(@"Files", nil),
        @"fileName": NSLocalizedString(@"File name", nil),
        @"size": NSLocalizedString(@"Size", nil),
        @"dropHint": NSLocalizedString(@"Place items to share.", nil),
        @"upload": NSLocalizedString(@"Upload", nil),
        @"uploadComplete": NSLocalizedString(@"Upload complete.", nil)
    };
    return [NSJSONSerialization dataWithJSONObject:translations options:0 error:nil];
}

- (NSDictionary *)webFileDescriptionsWithURLs:(NSMutableDictionary *)urls {
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    for (NSURL *url in self.sharedFilesForDownload) {
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil];
        if (!attributes || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
        NSString *fileID = [[NSUUID UUID].UUIDString lowercaseString];
        files[fileID] = @{@"id": fileID, @"fileName": url.lastPathComponent ?: @"File", @"size": attributes[NSFileSize] ?: @0, @"fileType": [self mimeTypeForPathExtension:url.pathExtension], @"sha256": [NSNull null], @"preview": [NSNull null], @"metadata": @{@"modified": [self modifiedDateString:attributes[NSFileModificationDate]] ?: [NSNull null]}};
        urls[fileID] = url;
    }
    return files;
}

- (NSString *)modifiedDateString:(NSDate *)date {
    if (![date isKindOfClass:[NSDate class]]) return nil;
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init]; formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"]; formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0]; formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; return [formatter stringFromDate:date];
}

- (NSString *)mimeTypeForPathExtension:(NSString *)extension {
    if (extension.length == 0) return @"application/octet-stream";
    CFStringRef uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension, (__bridge CFStringRef)extension, NULL);
    if (!uti) return @"application/octet-stream";
    CFStringRef mime = UTTypeCopyPreferredTagWithClass(uti, kUTTagClassMIMEType);
    CFRelease(uti);
    return CFBridgingRelease(mime) ?: @"application/octet-stream";
}

- (void)handlePrepareDownloadForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    if (![self.activeWebMode isEqualToString:@"download"]) { [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil]; return; }
    NSString *existingSessionID = state.query[@"sessionId"];
    NSMutableDictionary *existingSession = self.downloadSessions[existingSessionID];
    if (existingSession && [existingSession[@"remoteHost"] isEqualToString:state.remoteHost]) {
        [self respondWithJSONToSocket:socket status:200 object:@{@"info": [self localInfo], @"sessionId": existingSessionID, @"files": existingSession[@"files"]}];
        return;
    }
    NSString *requiredPIN = self.settingsStore.webPIN ?: self.settingsStore.receivePIN;
    if (requiredPIN.length && ![state.query[@"pin"] isEqualToString:requiredPIN]) {
        NSString *client = state.remoteHost ?: @"unknown";
        NSUInteger attempts = [self.webPINAttempts[client] unsignedIntegerValue] + 1;
        self.webPINAttempts[client] = @(attempts);
        if (self.webPINAttempts.count > 200) [self.webPINAttempts removeObjectForKey:self.webPINAttempts.allKeys.firstObject];
        [self respondToSocket:socket status:attempts >= 5 ? 429 : 401 reason:attempts >= 5 ? @"Too many attempts" : @"PIN required" body:nil];
        return;
    }
    [self.webPINAttempts removeObjectForKey:state.remoteHost ?: @"unknown"];
    NSMutableDictionary *sharedURLs = [NSMutableDictionary dictionary];
    NSDictionary *files = [self webFileDescriptionsWithURLs:sharedURLs];
    if (files.count == 0) { [self respondToSocket:socket status:404 reason:@"No files to share" body:nil]; return; }
    NSString *sessionID = [[NSUUID UUID].UUIDString lowercaseString];
    NSString *alias = [NSString stringWithFormat:@"Browser on %@", state.remoteHost];
    NSDictionary *senderInfo = @{@"alias": alias, @"version": @"2.2", @"deviceModel": @"Browser", @"deviceType": @"web", @"fingerprint": @"browser", @"port": @0, @"protocol": @"http", @"download": @NO};
    NSMutableSet *acceptedIDs = [NSMutableSet set];
    if (self.settingsStore.shareViaLinkAutoAccept) [acceptedIDs addObjectsFromArray:files.allKeys];
    void (^finish)(NSSet<NSString *> *) = ^(NSSet<NSString *> *selected) {
        dispatch_async(self.delegateQueue, ^{
            state.browserRequestID = nil;
            if (!socket.isConnected) return;
            NSMutableSet *valid = [selected mutableCopy] ?: [NSMutableSet set];
            [valid intersectSet:[NSSet setWithArray:files.allKeys]];
            if (!valid.count) { [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil]; return; }
            NSMutableDictionary *acceptedFiles = [NSMutableDictionary dictionary]; NSMutableDictionary *fileURLs = [NSMutableDictionary dictionary];
            for (NSString *fileID in files) {
                if (![valid containsObject:fileID]) continue;
                acceptedFiles[fileID] = files[fileID];
                NSURL *url = sharedURLs[fileID];
                if (url) fileURLs[fileID] = url;
            }
            self.downloadSessions[sessionID] = [@{@"remoteHost": state.remoteHost, @"files": acceptedFiles, @"fileURLs": fileURLs, @"createdAt": [NSDate date]} mutableCopy];
            NSDictionary *response = @{@"info": [self localInfo], @"sessionId": sessionID, @"files": acceptedFiles};
            [self respondWithJSONToSocket:socket status:200 object:response];
        });
    };
    if (acceptedIDs.count) finish(acceptedIDs);
    else {
        id<LSHTTPServerDelegate> delegate = self.delegate;
        if (!delegate) { [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil]; return; }
        state.browserRequestID = sessionID;
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate httpServer:self confirmIncomingTransferFrom:senderInfo files:files requestID:sessionID browserDownload:YES
                      completion:^(NSSet<NSString *> *selected, NSString *destination) { finish(selected); }];
        });
    }
}

- (void)handleWebDownloadForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    NSString *sessionID = state.query[@"sessionId"]; NSString *fileID = state.query[@"fileId"];
    NSDictionary *session = self.downloadSessions[sessionID];
    if (!session || ![session[@"remoteHost"] isEqualToString:state.remoteHost]) { [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil]; return; }
    NSDictionary *fileInfo = session[@"files"][fileID]; NSURL *url = session[@"fileURLs"][fileID];
    if (!fileInfo || !url) { [self respondToSocket:socket status:404 reason:@"Not Found" body:nil]; return; }
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:url.path];
    if (!handle) { [self respondToSocket:socket status:404 reason:@"Not Found" body:nil]; return; }
    state.isFileDownload = YES; state.fileHandle = handle; state.fileInfo = fileInfo;
    [self recordHTTPLogForSocket:socket status:200];
    NSString *name = [fileInfo[@"fileName"] lastPathComponent];
    NSMutableString *asciiName = [NSMutableString string];
    for (NSUInteger index = 0; index < name.length; index++) {
        unichar character = [name characterAtIndex:index];
        if (character < 32 || character > 126 || character == '"' || character == '\\') character = '_';
        [asciiName appendFormat:@"%C", character];
    }
    NSMutableCharacterSet *attributeCharacters = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [attributeCharacters formIntersectionWithCharacterSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"]];
    [attributeCharacters addCharactersInString:@"!#$&+-.^_\x60|~"];
    NSString *encodedName = [name stringByAddingPercentEncodingWithAllowedCharacters:attributeCharacters];
    NSString *header = [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %@\r\nContent-Disposition: attachment; filename=\"%@\"; filename*=UTF-8''%@\r\nConnection: close\r\n\r\n", fileInfo[@"size"] ?: @0, asciiName, encodedName];
    [socket writeData:[header dataUsingEncoding:NSUTF8StringEncoding] withTimeout:30.0 tag:LSHTTPResponseTag];
}

- (BOOL)cancelPendingRequestFromState:(LSHTTPConnectionState *)state sessionID:(NSString *)sessionID legacy:(BOOL)legacy {
    NSString *host = state.remoteHost ?: @"";
    NSDictionary *pending = self.pendingPrepareByHost[host];
    NSString *pendingID = pending[@"sessionID"];
    if (!pending || [pending[@"legacy"] boolValue] != legacy ||
        (sessionID.length && ![pendingID isEqualToString:sessionID])) return NO;
    GCDAsyncSocket *prepareSocket = pending[@"socket"];
    LSHTTPConnectionState *prepareState = self.states[[self keyForSocket:prepareSocket]];
    if (self.activeHTTPS && prepareState.clientFingerprint.length &&
        ![prepareState.clientFingerprint isEqualToString:state.clientFingerprint]) return NO;
    [self.pendingPrepareByHost removeObjectForKey:host];
    if ([self.pendingIncomingSessionID isEqualToString:pendingID]) self.pendingIncomingSessionID = nil;
    [self publishWithdrawnRequest:pendingID];
    [self respondToSocket:prepareSocket status:403 reason:@"Forbidden" body:nil];
    return YES;
}

- (void)handleLegacyCancelFromSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    [self cancelPendingRequestFromState:state sessionID:nil legacy:YES];
    NSString *sessionID = nil;
    for (NSString *candidate in self.sessions) {
        NSDictionary *candidateSession = self.sessions[candidate];
        BOOL sameIdentity = ![candidateSession[@"encrypted"] boolValue] ||
            [candidateSession[@"remoteFingerprint"] isEqualToString:state.clientFingerprint];
        if ([candidateSession[@"legacy"] boolValue] && [candidateSession[@"remoteHost"] isEqualToString:state.remoteHost] && sameIdentity) {
            sessionID = candidate;
            break;
        }
    }
    if (sessionID) [self endSession:sessionID state:LSReceiveStateCancelled];
    [self respondToSocket:socket status:200 reason:@"OK" body:nil];
}

- (void)handlePrepareUploadForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state legacy:(BOOL)legacy {
    NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:state.body options:0 error:nil];
    if (![payload isKindOfClass:[NSDictionary class]]) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return;
    }
    NSDictionary *rawSenderInfo = [payload[@"info"] isKindOfClass:[NSDictionary class]] ? payload[@"info"] : nil;
    NSDictionary *rawFiles = payload[@"files"];
    NSDictionary *incomingFiles = [rawFiles isKindOfClass:[NSDictionary class]] ? rawFiles : nil;
    NSMutableDictionary *senderFields = [rawSenderInfo mutableCopy];
    if (legacy && senderFields) {
        senderFields[@"fingerprint"] = senderFields[@"fingerprint"] ?: senderFields[@"token"] ?: @"";
        senderFields[@"download"] = senderFields[@"download"] ?: senderFields[@"hasWebInterface"] ?: @NO;
        senderFields[@"version"] = @"1.0";
    }
    NSDictionary *senderInfo = senderFields;
    NSMutableDictionary *normalizedFiles = [NSMutableDictionary dictionaryWithCapacity:incomingFiles.count];
    [incomingFiles enumerateKeysAndObjectsUsingBlock:^(id fileID, id entry, BOOL *stop) {
        if (![fileID isKindOfClass:[NSString class]] || ![entry isKindOfClass:[NSDictionary class]]) return;
        NSMutableDictionary *normalized = [entry mutableCopy];
        NSString *name = [normalized[@"fileName"] isKindOfClass:[NSString class]] ? normalized[@"fileName"] : nil;
        if (name) normalized[@"fileName"] = [name precomposedStringWithCanonicalMapping];
        if (legacy) {
            if (normalized[@"sha256"] == nil) normalized[@"sha256"] = normalized[@"hash"] ?: [NSNull null];
            [normalized removeObjectForKey:@"hash"];
        }
        normalizedFiles[fileID] = normalized;
    }];
    NSDictionary *files = normalizedFiles;
    NSString *claimedFingerprint = [senderInfo[@"fingerprint"] isKindOfClass:[NSString class]] ? senderInfo[@"fingerprint"] : @"";
    if (senderInfo == nil || files.count == 0) {
        [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
        return;
    }
    BOOL webUpload = [self.activeWebMode isEqualToString:@"upload"] && !state.clientFingerprint.length &&
        [senderInfo[@"deviceType"] isEqual:@"web"] && [senderInfo[@"port"] isEqual:@0];
    if (self.activeHTTPS && !webUpload && (!state.clientFingerprint.length ||
        [claimedFingerprint caseInsensitiveCompare:state.clientFingerprint] != NSOrderedSame)) {
        [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
        return;
    }
    if (self.sessions.count > 0 || self.pendingIncomingSessionID.length > 0) { [self respondToSocket:socket status:409 reason:@"Blocked by another session" body:nil]; return; }
    if (!self.activeHTTPS) state.clientFingerprint = claimedFingerprint;
    for (id fileID in files) {
        NSDictionary *file = [files[fileID] isKindOfClass:[NSDictionary class]] ? files[fileID] : nil;
        NSNumber *size = [file[@"size"] isKindOfClass:[NSNumber class]] ? file[@"size"] : nil;
        if (![fileID isKindOfClass:[NSString class]] || !file || !size || [size compare:@0] == NSOrderedAscending ||
            ![file[@"fileName"] isKindOfClass:[NSString class]]) {
            [self respondToSocket:socket status:400 reason:@"Bad Request" body:nil];
            return;
        }
    }

    NSString *requiredPIN = webUpload && self.settingsStore.webPIN.length > 0 ? self.settingsStore.webPIN : self.settingsStore.receivePIN;
    NSString *attemptKey = state.remoteHost ?: @"unknown";
    if (requiredPIN.length > 0 && ![state.query[@"pin"] isEqualToString:requiredPIN]) {
        NSUInteger attempts = [self.webPINAttempts[attemptKey] unsignedIntegerValue] + 1;
        self.webPINAttempts[attemptKey] = @(attempts);
        if (self.webPINAttempts.count > 200) [self.webPINAttempts removeObjectForKey:self.webPINAttempts.allKeys.firstObject];
        NSUInteger maximumAttempts = webUpload ? 3 : 5;
        BOOL blocked = attempts >= maximumAttempts;
        [self respondToSocket:socket status:blocked ? 429 : 401 reason:blocked ? @"Too many attempts" : @"PIN required" body:nil];
        return;
    }
    [self.webPINAttempts removeObjectForKey:attemptKey];

    if (files.count == 1) {
        NSDictionary *file = files.allValues.firstObject;
        NSString *type = [file[@"fileType"] isKindOfClass:[NSString class]] ? [file[@"fileType"] lowercaseString] : @"";
        NSString *preview = [file[@"preview"] isKindOfClass:[NSString class]] ? file[@"preview"] : nil;
        if ([type isEqualToString:@"text"] || [type hasPrefix:@"text/"]) {
            if (preview.length > 0 && [[preview dataUsingEncoding:NSUTF8StringEncoding] length] <= 16 * 1024) {
                id<LSHTTPServerDelegate> delegate = self.delegate;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [delegate httpServer:self didReceiveTextMessage:preview fromSender:senderInfo];
                });
                [self respondToSocket:socket status:204 reason:@"No Content" body:nil];
                return;
            }
        }
    }

    NSString *sessionID = [[NSUUID UUID].UUIDString lowercaseString];
    self.pendingIncomingSessionID = sessionID;
    self.pendingPrepareByHost[state.remoteHost ?: @"unknown"] = @{@"sessionID": sessionID, @"socket": socket, @"legacy": @(legacy)};
    state.sessionID = sessionID;
    NSMutableDictionary<NSString *, NSString *> *tokens = [NSMutableDictionary dictionaryWithCapacity:files.count];
    for (NSString *fileID in files) {
        tokens[fileID] = [[NSUUID UUID].UUIDString lowercaseString];
    }

    id<LSHTTPServerDelegate> delegate = self.delegate;
    if (delegate == nil) {
        self.pendingIncomingSessionID = nil;
        [self.pendingPrepareByHost removeObjectForKey:state.remoteHost ?: @"unknown"];
        [self respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
        return;
    }

    NSString *senderFingerprint = state.clientFingerprint.length > 0 ? state.clientFingerprint : claimedFingerprint;
    NSMutableDictionary *peerInfo = [senderInfo mutableCopy];
    [peerInfo removeObjectForKey:@"verifiedHost"];
    if (self.activeHTTPS && state.remoteHost.length && state.clientFingerprint.length) {
        peerInfo[@"verifiedHost"] = state.remoteHost;
        peerInfo[@"fingerprint"] = senderFingerprint;
        peerInfo[@"protocol"] = @"https";
    }
    BOOL isFavorite = NO;
    BOOL isPaired = NO;
    for (NSDictionary *favorite in self.settingsStore.favorites) {
        if (self.activeHTTPS && state.clientFingerprint.length &&
            [senderFingerprint caseInsensitiveCompare:favorite[@"fingerprint"] ?: @""] == NSOrderedSame) {
            isFavorite = YES;
            isPaired = [favorite[@"paired"] boolValue];
            break;
        }
    }
    NSMutableSet<NSString *> *automaticIDs = [NSMutableSet set];
    if (self.settingsStore.quickSave || isPaired || (self.settingsStore.quickSaveFromFavorites && isFavorite) ||
        (webUpload && self.settingsStore.receiveViaLinkAutoAccept)) {
        [automaticIDs addObjectsFromArray:files.allKeys];
    }

    __weak typeof(self) weakSelf = self;
    LSFileRequestDecision acceptFiles = ^(NSSet<NSString *> *acceptedFileIDs, NSString *destination) {
        dispatch_async(weakSelf.delegateQueue, ^{
                NSString *pendingHost = state.remoteHost ?: @"unknown";
                if (!socket.isConnected) {
                    if ([weakSelf.pendingIncomingSessionID isEqualToString:sessionID]) weakSelf.pendingIncomingSessionID = nil;
                    if ([weakSelf.pendingPrepareByHost[pendingHost][@"sessionID"] isEqualToString:sessionID]) [weakSelf.pendingPrepareByHost removeObjectForKey:pendingHost];
                    return;
                }
                if (![weakSelf.pendingPrepareByHost[pendingHost][@"sessionID"] isEqualToString:sessionID]) return;
                NSMutableSet *validIDs = [acceptedFileIDs mutableCopy] ?: [NSMutableSet set];
                [validIDs intersectSet:[NSSet setWithArray:files.allKeys]];
                if (validIDs.count == 0) {
                    if ([weakSelf.pendingIncomingSessionID isEqualToString:sessionID]) weakSelf.pendingIncomingSessionID = nil;
                    [weakSelf.pendingPrepareByHost removeObjectForKey:pendingHost];
                    [weakSelf respondToSocket:socket status:403 reason:@"Forbidden" body:nil];
                    return;
                }

                NSMutableDictionary *acceptedTokens = [NSMutableDictionary dictionaryWithCapacity:validIDs.count];
                NSMutableDictionary *acceptedFiles = [NSMutableDictionary dictionaryWithCapacity:validIDs.count];
                for (NSString *fileID in validIDs) {
                    acceptedTokens[fileID] = tokens[fileID];
                    acceptedFiles[fileID] = files[fileID];
                }

                NSMutableSet *completedFiles = [NSMutableSet set];
                NSMutableSet *uploadingFiles = [NSMutableSet set];
                weakSelf.sessions[sessionID] = [@{
                    @"remoteHost": state.remoteHost,
                    @"remoteFingerprint": senderFingerprint ?: @"",
                    @"legacy": @(legacy),
                    @"senderInfo": peerInfo,
                    @"files": acceptedFiles,
                    @"tokens": acceptedTokens,
                    @"encrypted": @(weakSelf.activeHTTPS && !webUpload),
                    @"completedFiles": completedFiles,
                    @"uploadingFiles": uploadingFiles,
                    @"receivedBytes": [NSMutableDictionary dictionary],
                    @"destination": destination.length ? destination : weakSelf.settingsStore.destination,
                    @"lastActivity": [NSDate date],
                    @"lastProgress": [NSDate distantPast]
                } mutableCopy];
                if ([weakSelf.pendingIncomingSessionID isEqualToString:sessionID]) weakSelf.pendingIncomingSessionID = nil;
                [weakSelf.pendingPrepareByHost removeObjectForKey:pendingHost];
                NSDictionary *response = legacy ? acceptedTokens : @{@"sessionId": sessionID, @"files": acceptedTokens};
                [weakSelf respondWithJSONToSocket:socket status:200 object:response];
                [weakSelf publishSession:sessionID state:LSReceiveStateActive];
                [weakSelf checkTimeoutForSession:sessionID after:120.0];
        });
    };
    if (automaticIDs.count > 0) {
        acceptFiles(automaticIDs, self.settingsStore.destination);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate httpServer:weakSelf confirmIncomingTransferFrom:peerInfo files:files requestID:sessionID browserDownload:NO
                      completion:acceptFiles];
        });
    }
}

- (void)finishFileUploadForSocket:(GCDAsyncSocket *)socket state:(LSHTTPConnectionState *)state {
    @try {
        [state.fileHandle closeFile];
    } @catch (NSException *exception) {
        [self removePartialFileForState:state];
        [self endSession:state.sessionID state:LSReceiveStateFailed];
        [self respondToSocket:socket status:500 reason:@"Internal Server Error" body:nil];
        return;
    }
    state.fileHandle = nil;

    if (self.settingsStore.verifyChecksums && state.expectedChecksum.length > 0) {
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &state->checksumContext);
        NSMutableString *actualChecksum = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
        for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
            [actualChecksum appendFormat:@"%02x", digest[index]];
        }
        if ([actualChecksum caseInsensitiveCompare:state.expectedChecksum] != NSOrderedSame) {
            [self removePartialFileForState:state];
            [self endSession:state.sessionID state:LSReceiveStateFailed];
            [self respondToSocket:socket status:422 reason:@"Unprocessable Entity" body:nil];
            return;
        }
    }

    NSDate *modifiedDate = [self modifiedDateFromFileInfo:state.fileInfo];
    if (modifiedDate) {
        [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: modifiedDate} ofItemAtPath:state.destinationURL.path error:nil];
    }

    NSMutableDictionary *session = self.sessions[state.sessionID];
    [session[@"uploadingFiles"] removeObject:state.fileID];
    [session[@"completedFiles"] addObject:state.fileID];
    session[@"receivedBytes"][state.fileID] = @(state.totalBodyBytes);
    NSUInteger expectedFileCount = [session[@"files"] count];
    id<LSHTTPServerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(httpServer:didSaveFileAtURL:fileInfo:fromSender:)]) {
        NSURL *savedURL = state.destinationURL;
        NSDictionary *savedFileInfo = state.fileInfo;
        NSDictionary *senderInfo = session[@"senderInfo"] ?: @{};
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate httpServer:self didSaveFileAtURL:savedURL fileInfo:savedFileInfo fromSender:senderInfo];
        });
    }
    [self respondToSocket:socket status:200 reason:@"OK" body:nil];
    if ([session[@"completedFiles"] count] >= expectedFileCount) {
        [self endSession:state.sessionID state:LSReceiveStateFinished];
    } else {
        [self publishSession:state.sessionID state:LSReceiveStateActive];
    }
}

- (NSDictionary *)localInfo {
    return @{
        @"alias": self.deviceName,
        @"version": @"2.2",
        @"deviceModel": self.settingsStore.deviceModel,
        @"deviceType": self.settingsStore.deviceType,
        @"fingerprint": self.activeHTTPS ? self.identityManager.fingerprint : self.settingsStore.httpFingerprint,
        @"port": @(self.activePort),
        @"protocol": self.activeHTTPS ? @"https" : @"http",
        @"download": @([self.activeWebMode isEqualToString:@"download"])
    };
}

- (NSDictionary *)legacyInfo {
    NSDictionary *info = [self localInfo];
    NSString *legacyDeviceType = info[@"deviceType"];
    if (![(@[@"desktop", @"mobile", @"web"]) containsObject:legacyDeviceType]) legacyDeviceType = @"desktop";
    return @{
        @"alias": info[@"alias"] ?: @"Mac",
        @"deviceModel": info[@"deviceModel"] ?: @"",
        @"deviceType": legacyDeviceType ?: @"desktop",
        @"fingerprint": info[@"fingerprint"] ?: @"",
        @"token": info[@"fingerprint"] ?: @"",
        @"version": @"1.0",
        @"port": info[@"port"] ?: @53317,
        @"protocol": info[@"protocol"] ?: @"http",
        @"download": info[@"download"] ?: @NO
    };
}

- (NSURL *)uniqueDestinationURLForFileName:(NSString *)fileName destination:(NSString *)destination {
    NSString *relativeName = [fileName isKindOfClass:[NSString class]] ? [[fileName precomposedStringWithCanonicalMapping] stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] : @"Received file";
    if (relativeName.length == 0 || [relativeName hasPrefix:@"/"] || [relativeName hasPrefix:@"~"]) {
        return nil;
    }

    NSMutableArray<NSString *> *safeComponents = [NSMutableArray array];
    for (NSString *component in [relativeName componentsSeparatedByString:@"/"]) {
        NSString *safeComponent = [component stringByReplacingOccurrencesOfString:@":" withString:@"_"];
        safeComponent = [safeComponent precomposedStringWithCanonicalMapping];
        if (safeComponent.length == 0 || [safeComponent isEqualToString:@"."] || [safeComponent isEqualToString:@".."] ||
            [safeComponent rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
            return nil;
        }
        [safeComponents addObject:safeComponent];
    }
    if (safeComponents.count == 0) return nil;

    NSArray<NSString *> *downloads = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES);
    NSString *root = destination.length > 0 ? destination : downloads.firstObject;
    if (root.length == 0) root = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
    root = [root stringByStandardizingPath];
    NSString *resolvedRoot = [[[NSURL fileURLWithPath:root isDirectory:YES] URLByResolvingSymlinksInPath].path stringByStandardizingPath];
    NSString *subdirectory = safeComponents.count > 1 ? [[safeComponents subarrayWithRange:NSMakeRange(0, safeComponents.count - 1)] componentsJoinedByString:@"/"] : @"";
    NSString *directory = subdirectory.length > 0 ? [root stringByAppendingPathComponent:subdirectory] : root;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil]) return nil;
    NSString *resolvedDirectory = [[[NSURL fileURLWithPath:directory isDirectory:YES] URLByResolvingSymlinksInPath].path stringByStandardizingPath];
    NSString *resolvedRootPrefix = [resolvedRoot stringByAppendingString:@"/"];
    if (![resolvedDirectory isEqualToString:resolvedRoot] && ![resolvedDirectory hasPrefix:resolvedRootPrefix]) return nil;
    NSString *safeName = safeComponents.lastObject;

    NSString *baseName = [safeName stringByDeletingPathExtension];
    NSString *extension = safeName.pathExtension;
    for (NSUInteger index = 0; index < 10000; index++) {
        NSString *candidate = safeName;
        if (index > 0) {
            NSString *numberedBaseName = [baseName stringByAppendingFormat:@" (%lu)", (unsigned long)index];
            candidate = extension.length > 0 ? [numberedBaseName stringByAppendingPathExtension:extension] : numberedBaseName;
        }
        NSURL *url = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:candidate]];
        if (![[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
            return url;
        }
    }
    return nil;
}

- (NSDate *)modifiedDateFromFileInfo:(NSDictionary *)fileInfo {
    NSString *value = fileInfo[@"metadata"][@"modified"];
    if (![value isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSArray<NSString *> *formats = @[
        @"yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
        @"yyyy-MM-dd'T'HH:mm:ssXXXXX",
        @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        @"yyyy-MM-dd'T'HH:mm:ss'Z'"
    ];
    for (NSString *format in formats) {
        formatter.dateFormat = format;
        NSDate *date = [formatter dateFromString:value];
        if (date) {
            return date;
        }
    }
    return nil;
}

- (void)removePartialFileForState:(LSHTTPConnectionState *)state {
    @try {
        [state.fileHandle closeFile];
    } @catch (NSException *exception) {
    }
    state.fileHandle = nil;
    if (state.destinationURL) {
        [[NSFileManager defaultManager] removeItemAtURL:state.destinationURL error:nil];
    }
    NSMutableDictionary *session = self.sessions[state.sessionID];
    [session[@"uploadingFiles"] removeObject:state.fileID];
}

- (void)respondWithJSONToSocket:(GCDAsyncSocket *)socket status:(NSInteger)status object:(id)object {
    NSData *body = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    [self respondToSocket:socket status:status reason:status == 200 ? @"OK" : @"Error" body:body];
}

- (void)respondToSocket:(GCDAsyncSocket *)socket status:(NSInteger)status reason:(NSString *)reason body:(NSData *)body {
    [self respondToSocket:socket status:status reason:reason contentType:@"application/json" body:body];
}

- (void)respondToSocket:(GCDAsyncSocket *)socket status:(NSInteger)status reason:(NSString *)reason contentType:(NSString *)contentType body:(NSData *)body {
    if (!socket.isConnected) {
        return;
    }
    [self recordHTTPLogForSocket:socket status:status];
    NSData *responseBody = body ?: [NSData data];
    NSString *header = [NSString stringWithFormat:@"HTTP/1.1 %ld %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                        (long)status, reason, contentType ?: @"application/octet-stream", (unsigned long)responseBody.length];
    NSMutableData *response = [[header dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [response appendData:responseBody];
    [socket writeData:response withTimeout:30.0 tag:LSHTTPResponseTag];
}

@end
