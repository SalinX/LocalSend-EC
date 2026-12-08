#import "LSHTTPClient.h"
#import "LSDiscoveryService.h"
#import "LSDevice.h"
#import "LSIdentityManager.h"
#import "LSSettingsStore.h"
#import "LSWebRTCBridge.h"
#import <CommonCrypto/CommonDigest.h>
#import <CFNetwork/CFNetwork.h>
#import "GCDAsyncSocket.h"

static NSString * const LSHTTPClientErrorDomain = @"org.localsend.client";
static NSString * const LSHTTPExchangeErrorDomain = @"org.localsend.http-exchange";

typedef void (^LSHTTPExchangeCompletion)(NSInteger statusCode, NSData *responseBody, NSString *peerFingerprint, NSError *error);
typedef void (^LSHTTPExchangeProgress)(unsigned long long bytesSent);

static NSString *LSFingerprintForCertificateData(NSData *certificateData) {
    if (certificateData.length == 0) return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(certificateData.bytes, (CC_LONG)certificateData.length, digest);
    NSMutableString *fingerprint = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) [fingerprint appendFormat:@"%02X", digest[index]];
    return fingerprint;
}

@interface LSHTTPExchange : NSObject <GCDAsyncSocketDelegate>
@property (nonatomic, strong) dispatch_queue_t delegateQueue;
@property (nonatomic, strong) GCDAsyncSocket *socket;
@property (nonatomic, strong) LSIdentityManager *identityManager;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSUInteger port;
@property (nonatomic, assign) BOOL secure;
@property (nonatomic, copy) NSString *expectedFingerprint;
@property (nonatomic, assign) BOOL allowFirstContact;
@property (nonatomic, assign) NSTimeInterval connectionTimeout;
@property (nonatomic, assign) NSTimeInterval requestTimeout;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *requestTarget;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy) NSData *requestBody;
@property (nonatomic, strong) NSURL *uploadFileURL;
@property (nonatomic, assign) unsigned long long uploadFileSize;
@property (nonatomic, strong) NSFileHandle *fileHandle;
@property (nonatomic, assign) NSUInteger currentChunkLength;
@property (nonatomic, assign) unsigned long long bytesSent;
@property (nonatomic, copy) NSString *peerFingerprint;
@property (nonatomic, strong) NSMutableData *responseBody;
@property (nonatomic, assign) NSInteger responseStatus;
@property (nonatomic, copy) LSHTTPExchangeCompletion completion;
@property (nonatomic, copy) LSHTTPExchangeProgress progress;
@property (nonatomic, assign) BOOL finished;
- (instancetype)initWithHost:(NSString *)host
                        port:(NSUInteger)port
                      secure:(BOOL)secure
             identityManager:(LSIdentityManager *)identityManager
         expectedFingerprint:(NSString *)expectedFingerprint
            allowFirstContact:(BOOL)allowFirstContact
            connectionTimeout:(NSTimeInterval)connectionTimeout
                      method:(NSString *)method
                       target:(NSString *)requestTarget
                     headers:(NSDictionary<NSString *, NSString *> *)headers
                        body:(NSData *)body
                    fileURL:(NSURL *)fileURL
                    fileSize:(unsigned long long)fileSize
                    progress:(LSHTTPExchangeProgress)progress
                  completion:(LSHTTPExchangeCompletion)completion;
- (void)start;
- (void)cancel;
@end

@implementation LSHTTPExchange

- (instancetype)initWithHost:(NSString *)host
                        port:(NSUInteger)port
                      secure:(BOOL)secure
             identityManager:(LSIdentityManager *)identityManager
         expectedFingerprint:(NSString *)expectedFingerprint
            allowFirstContact:(BOOL)allowFirstContact
            connectionTimeout:(NSTimeInterval)connectionTimeout
                      method:(NSString *)method
                       target:(NSString *)requestTarget
                     headers:(NSDictionary<NSString *, NSString *> *)headers
                        body:(NSData *)body
                     fileURL:(NSURL *)fileURL
                    fileSize:(unsigned long long)fileSize
                    progress:(LSHTTPExchangeProgress)progress
                  completion:(LSHTTPExchangeCompletion)completion {
    self = [super init];
    if (self) {
        _host = [host copy];
        _port = port;
        _secure = secure;
        _identityManager = identityManager;
        _expectedFingerprint = [[expectedFingerprint stringByReplacingOccurrencesOfString:@":" withString:@""] uppercaseString];
        _allowFirstContact = allowFirstContact;
        _connectionTimeout = connectionTimeout;
        _method = [method copy];
        _requestTarget = [requestTarget copy];
        _headers = [headers copy] ?: @{};
        _requestBody = [body copy];
        _uploadFileURL = fileURL;
        _uploadFileSize = fileSize;
        _responseBody = [NSMutableData data];
        _progress = [progress copy];
        _completion = [completion copy];
        _delegateQueue = dispatch_queue_create("org.localsend.http-exchange", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)start {
    if (self.secure && self.identityManager.identity == NULL) {
        [self finishWithStatus:0 body:nil error:[self errorWithCode:1 message:@"The secure device identity is unavailable."]];
        return;
    }
    self.socket = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:self.delegateQueue];
    NSError *error = nil;
    if (![self.socket connectToHost:self.host onPort:(uint16_t)self.port withTimeout:self.connectionTimeout error:&error]) {
        [self finishWithStatus:0 body:nil error:error ?: [self errorWithCode:2 message:@"Could not connect to the destination."]];
        return;
    }
    if (self.requestTimeout > 0) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.requestTimeout * NSEC_PER_SEC)), self.delegateQueue, ^{
            [weakSelf finishWithStatus:0 body:nil error:[weakSelf errorWithCode:NSURLErrorTimedOut message:NSLocalizedString(@"The connection test timed out.", nil)]];
        });
    }
}

- (void)cancel {
    dispatch_async(self.delegateQueue, ^{
        [self finishWithStatus:0 body:nil error:[self errorWithCode:NSURLErrorCancelled message:@"The request was cancelled."]];
    });
}

- (void)socket:(GCDAsyncSocket *)socket didConnectToHost:(NSString *)host port:(uint16_t)port {
    if (!self.secure) {
        [self writeRequestHeaders];
        return;
    }
    NSArray *certificates = @[(__bridge id)self.identityManager.identity];
    NSString *peerIDString = [NSString stringWithFormat:@"%@:%lu", self.host, (unsigned long)self.port];
    NSDictionary *tlsSettings = @{
        GCDAsyncSocketSSLCertificates: certificates,
        GCDAsyncSocketManuallyEvaluateTrust: @YES,
        GCDAsyncSocketSSLPeerID: [peerIDString dataUsingEncoding:NSUTF8StringEncoding],
        (__bridge NSString *)kCFStreamSSLPeerName: self.host
    };
    [socket startTLS:tlsSettings];
}

- (void)socket:(GCDAsyncSocket *)socket didReceiveTrust:(SecTrustRef)trust completionHandler:(void (^)(BOOL))completionHandler {
    if (trust == NULL || SecTrustGetCertificateCount(trust) == 0) {
        completionHandler(NO);
        return;
    }
    SecCertificateRef certificate = SecTrustGetCertificateAtIndex(trust, 0);
    NSData *certificateData = certificate != NULL ? CFBridgingRelease(SecCertificateCopyData(certificate)) : nil;
    NSString *actualFingerprint = LSFingerprintForCertificateData(certificateData);
    BOOL trusted = actualFingerprint.length > 0 && (self.allowFirstContact || [actualFingerprint isEqualToString:self.expectedFingerprint]);
    if (trusted) self.peerFingerprint = actualFingerprint;
    completionHandler(trusted);
}

- (void)socketDidSecure:(GCDAsyncSocket *)socket {
    [self writeRequestHeaders];
}

- (void)writeRequestHeaders {
    NSString *hostHeader = self.host;
    if ([hostHeader containsString:@":"] && ![hostHeader hasPrefix:@"["]) {
        hostHeader = [hostHeader stringByReplacingOccurrencesOfString:@"%" withString:@"%25"];
        hostHeader = [NSString stringWithFormat:@"[%@]", hostHeader];
    }
    unsigned long long contentLength = self.uploadFileURL != nil ? self.uploadFileSize : self.requestBody.length;
    NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *userAgent = version.length ? [@"LocalSend/" stringByAppendingString:version] : @"LocalSend";
    NSMutableString *request = [NSMutableString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: %@:%lu\r\nConnection: close\r\nContent-Length: %llu\r\nUser-Agent: %@\r\n", self.method, self.requestTarget, hostHeader, (unsigned long)self.port, contentLength, userAgent];
    NSArray<NSString *> *headerNames = [self.headers.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    for (NSString *name in headerNames) {
        NSString *value = [self.headers[name] stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        value = [value stringByReplacingOccurrencesOfString:@"\n" withString:@""];
        [request appendFormat:@"%@: %@\r\n", name, value];
    }
    [request appendString:@"\r\n"];
    [self.socket writeData:[request dataUsingEncoding:NSUTF8StringEncoding] withTimeout:-1 tag:1];
}

- (void)socket:(GCDAsyncSocket *)socket didWriteDataWithTag:(long)tag {
    if (self.finished) return;
    if (tag == 1) {
        if (self.uploadFileURL != nil) {
            NSError *error = nil;
            self.fileHandle = [NSFileHandle fileHandleForReadingFromURL:self.uploadFileURL error:&error];
            if (self.fileHandle == nil) {
                [self finishWithStatus:0 body:nil error:error ?: [self errorWithCode:3 message:@"Could not open the file for transfer."]];
                return;
            }
            [self writeNextFileChunk];
        } else if (self.requestBody.length > 0) {
            [socket writeData:self.requestBody withTimeout:-1 tag:2];
        } else {
            [self beginReadingResponse];
        }
    } else if (tag == 2) {
        [self beginReadingResponse];
    } else if (tag == 3) {
        self.bytesSent += self.currentChunkLength;
        self.currentChunkLength = 0;
        LSHTTPExchangeProgress progress = self.progress;
        unsigned long long sent = self.bytesSent;
        if (progress) dispatch_async(dispatch_get_main_queue(), ^{ progress(sent); });
        [self writeNextFileChunk];
    }
}

- (void)writeNextFileChunk {
    NSData *chunk = [self.fileHandle readDataOfLength:256 * 1024];
    if (chunk.length == 0) {
        [self.fileHandle closeFile];
        self.fileHandle = nil;
        [self beginReadingResponse];
        return;
    }
    self.currentChunkLength = chunk.length;
    [self.socket writeData:chunk withTimeout:-1 tag:3];
}

- (void)beginReadingResponse {
    [self.socket readDataToData:[@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] withTimeout:30.0 tag:10];
}

- (void)socket:(GCDAsyncSocket *)socket didReadData:(NSData *)data withTag:(long)tag {
    if (self.finished) return;
    if (tag == 10) {
        [self parseResponseHeaders:data];
    } else if (tag == 11) {
        [self finishWithStatus:self.responseStatus body:data error:nil];
    } else if (tag == 12) {
        NSData *decodedBody = [self decodeChunkedBody:data];
        if (decodedBody == nil) {
            [self finishWithStatus:self.responseStatus body:nil error:[self errorWithCode:4 message:@"The destination returned a malformed HTTP response."]];
            return;
        }
        [self finishWithStatus:self.responseStatus body:decodedBody error:nil];
    } else if (tag == 13) {
        [self.responseBody appendData:data];
        if (self.responseBody.length > 16 * 1024 * 1024) {
            [self finishWithStatus:0 body:nil error:[self errorWithCode:5 message:@"The destination response was too large."]];
            return;
        }
        [socket readDataWithTimeout:30.0 tag:13];
    }
}

- (void)parseResponseHeaders:(NSData *)headerData {
    NSString *headerText = [[NSString alloc] initWithData:headerData encoding:NSASCIIStringEncoding];
    NSArray<NSString *> *lines = [headerText componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *statusParts = lines.firstObject.length ? [lines.firstObject componentsSeparatedByString:@" "] : @[];
    if (statusParts.count < 2) {
        [self finishWithStatus:0 body:nil error:[self errorWithCode:4 message:@"The destination returned malformed HTTP headers."]];
        return;
    }
    self.responseStatus = [statusParts[1] integerValue];
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger index = 1; index < lines.count; index++) {
        NSString *line = lines[index];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        headers[name] = value;
    }
    NSString *transferEncoding = [headers[@"transfer-encoding"] lowercaseString];
    if ([transferEncoding containsString:@"chunked"]) {
        NSData *terminator = [@"\r\n0\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
        [self.socket readDataToData:terminator withTimeout:30.0 tag:12];
        return;
    }
    NSString *contentLength = headers[@"content-length"];
    if (contentLength.length > 0) {
        unsigned long long length = contentLength.longLongValue;
        if (length > 16 * 1024 * 1024) {
            [self finishWithStatus:0 body:nil error:[self errorWithCode:5 message:@"The destination response was too large."]];
            return;
        }
        if (length == 0) {
            [self finishWithStatus:self.responseStatus body:[NSData data] error:nil];
            return;
        }
        [self.socket readDataToLength:(NSUInteger)length withTimeout:30.0 tag:11];
        return;
    }
    if (self.responseStatus == 204 || self.responseStatus == 304) {
        [self finishWithStatus:self.responseStatus body:[NSData data] error:nil];
        return;
    }
    [self.socket readDataWithTimeout:30.0 tag:13];
}

- (NSData *)decodeChunkedBody:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    NSMutableData *body = [NSMutableData data];
    NSUInteger cursor = 0;
    while (cursor < length) {
        NSUInteger lineEnd = cursor;
        while (lineEnd + 1 < length && !(bytes[lineEnd] == '\r' && bytes[lineEnd + 1] == '\n')) lineEnd++;
        if (lineEnd + 1 >= length) return nil;
        NSString *sizeLine = [[NSString alloc] initWithBytes:bytes + cursor length:lineEnd - cursor encoding:NSASCIIStringEncoding];
        NSString *sizeToken = [[sizeLine componentsSeparatedByString:@";"] firstObject];
        unsigned long long chunkLength = 0;
        NSScanner *scanner = [NSScanner scannerWithString:sizeToken ?: @""];
        if (![scanner scanHexLongLong:&chunkLength] || !scanner.isAtEnd) return nil;
        cursor = lineEnd + 2;
        if (chunkLength == 0) return body;
        if (chunkLength > length - cursor || length - cursor - (NSUInteger)chunkLength < 2) return nil;
        [body appendBytes:bytes + cursor length:(NSUInteger)chunkLength];
        cursor += (NSUInteger)chunkLength + 2;
    }
    return nil;
}

- (void)socketDidDisconnect:(GCDAsyncSocket *)socket withError:(NSError *)error {
    if (self.finished) return;
    if (self.responseStatus > 0) {
        [self finishWithStatus:self.responseStatus body:self.responseBody error:nil];
    } else {
        [self finishWithStatus:0 body:nil error:error ?: [self errorWithCode:6 message:@"The destination closed the connection."]];
    }
}

- (void)finishWithStatus:(NSInteger)status body:(NSData *)body error:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    @try { [self.fileHandle closeFile]; } @catch (__unused NSException *exception) {}
    self.fileHandle = nil;
    [self.socket disconnect];
    LSHTTPExchangeCompletion completion = self.completion;
    self.completion = nil;
    self.progress = nil;
    if (completion) {
        NSString *fingerprint = self.peerFingerprint;
        NSData *responseBody = [body copy];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(status, responseBody, fingerprint, error); });
    }
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:LSHTTPExchangeErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"The HTTP connection failed."}];
}

@end

@interface LSHTTPClient ()
@property (nonatomic, strong) LSIdentityManager *identityManager;
@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, strong) LSSettingsStore *settingsStore;
@property (nonatomic, strong) LSHTTPExchange *activeExchange;
@property (nonatomic, strong) LSDevice *targetDevice;
@property (nonatomic, copy) NSArray<NSURL *> *fileURLs;
@property (nonatomic, copy) NSDictionary<NSString *, NSURL *> *fileURLsByID;
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *fileDescriptions;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *fileTokens;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSArray<NSString *> *acceptedFileIDs;
@property (nonatomic, copy) NSDictionary *localInfo;
@property (nonatomic, copy) LSHTTPClientProgressHandler progressHandler;
@property (nonatomic, copy) LSHTTPClientCompletionHandler completionHandler;
@property (nonatomic, assign) NSUInteger currentFileIndex;
@property (nonatomic, assign) unsigned long long completedBytes;
@property (nonatomic, assign) unsigned long long totalBytes;
@property (nonatomic, assign) BOOL sending;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, copy) NSString *pendingMessage;
@property (nonatomic, assign) BOOL allowFirstContactPin;
@property (nonatomic, assign) NSTimeInterval connectionTimeout;
@property (nonatomic, copy) void (^probeCompletion)(LSDevice *device, NSError *error);
- (void)beginProbeToDevice:(LSDevice *)device allowFirstContact:(BOOL)allowFirstContact completion:(void (^)(LSDevice *, NSError *))completion;
@end

@implementation LSHTTPClient

- (BOOL)usesLegacyRoutes {
    return [self.targetDevice.version isEqualToString:@"1.0"];
}

- (instancetype)initWithIdentityManager:(LSIdentityManager *)identityManager deviceName:(NSString *)deviceName settingsStore:(LSSettingsStore *)settingsStore {
    self = [super init];
    if (self) {
        _identityManager = identityManager;
        _deviceName = [deviceName copy];
        _settingsStore = settingsStore;
        _connectionTimeout = 10.0;
    }
    return self;
}

- (NSDictionary *)localDeviceInfo {
    NSString *fingerprint = (self.settingsStore.usesHTTPS || [self.targetDevice.protocol isEqualToString:@"https"])
        ? (self.identityManager.fingerprint ?: @"")
        : (self.settingsStore.httpFingerprint ?: @"");
    NSDictionary *info = @{
        @"alias": self.deviceName.length > 0 ? self.deviceName : @"Mac",
        @"version": @"2.2",
        @"deviceModel": self.settingsStore.deviceModel,
        @"deviceType": self.settingsStore.deviceType.length > 0 ? self.settingsStore.deviceType : @"desktop",
        @"fingerprint": fingerprint,
        @"port": @(self.settingsStore.port),
        @"protocol": self.settingsStore.usesHTTPS ? @"https" : @"http",
        @"download": @NO
    };
    if (![self usesLegacyRoutes]) return info;
    NSString *legacyDeviceType = info[@"deviceType"];
    if (![(@[@"desktop", @"mobile", @"web"]) containsObject:legacyDeviceType]) legacyDeviceType = @"desktop";
    return @{
        @"alias": info[@"alias"],
        @"version": info[@"version"],
        @"deviceModel": info[@"deviceModel"],
        @"deviceType": legacyDeviceType,
        @"fingerprint": info[@"fingerprint"],
        @"port": info[@"port"],
        @"protocol": info[@"protocol"],
        @"download": info[@"download"]
    };
}

- (NSArray<NSURL *> *)completedFileURLs {
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSUInteger index = 0; index < self.currentFileIndex; index++) {
        NSURL *url = self.fileURLsByID[self.acceptedFileIDs[index]];
        if (url) [files addObject:url];
    }
    return files;
}

- (void)sendFiles:(NSArray<NSURL *> *)files toDevice:(LSDevice *)device progress:(LSHTTPClientProgressHandler)progress completion:(LSHTTPClientCompletionHandler)completion {
    if (self.sending) {
        if (completion) {
            completion([self errorWithCode:1 message:@"A send is already in progress."]);
        }
        return;
    }
    if (files.count == 0 || device == nil) {
        if (completion) {
            completion([self errorWithCode:2 message:@"Choose at least one file and a nearby device."]);
        }
        return;
    }
    if ([device.protocol isEqualToString:@"https"] && (self.identityManager.identity == NULL || self.identityManager.fingerprint.length == 0)) {
        if (completion) {
            completion([self errorWithCode:3 message:@"The secure device identity is unavailable."]);
        }
        return;
    }

    self.sending = YES;
    self.finished = NO;
    self.cancelled = NO;
    self.targetDevice = device;
    self.fileURLs = [files copy];
    self.progressHandler = progress;
    self.completionHandler = completion;
    self.currentFileIndex = 0;
    self.completedBytes = 0;
    self.totalBytes = 0;
    self.sessionID = nil;
    self.fileTokens = @{};

    NSMutableArray<NSDictionary *> *fileEntries = [NSMutableArray array];
    for (NSURL *selectedURL in files) {
        BOOL isDirectory = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:selectedURL.path isDirectory:&isDirectory]) {
            [self finishWithError:[self errorWithCode:4 message:[NSString stringWithFormat:@"Cannot read %@.", selectedURL.lastPathComponent]]];
            return;
        }
        if (isDirectory) {
            NSString *rootPath = [[selectedURL.path stringByResolvingSymlinksInPath] stringByStandardizingPath];
            NSString *rootPrefix = [rootPath stringByAppendingString:@"/"];
            NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtURL:selectedURL
                                                                         includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                                            options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                       errorHandler:^BOOL(NSURL *url, NSError *error) { return YES; }];
            for (NSURL *childURL in enumerator) {
                NSNumber *childDirectory = nil;
                [childURL getResourceValue:&childDirectory forKey:NSURLIsDirectoryKey error:nil];
                if (childDirectory.boolValue) continue;
                NSString *childPath = [[childURL.path stringByResolvingSymlinksInPath] stringByStandardizingPath];
                if (![childPath hasPrefix:rootPrefix]) continue;
                NSString *relativePath = [childPath substringFromIndex:rootPrefix.length];
                NSString *fileName = [selectedURL.lastPathComponent stringByAppendingPathComponent:relativePath];
                [fileEntries addObject:@{@"url": childURL, @"name": fileName}];
            }
        } else {
            [fileEntries addObject:@{@"url": selectedURL, @"name": selectedURL.lastPathComponent}];
        }
    }
    if (fileEntries.count == 0) {
        [self finishWithError:[self errorWithCode:4 message:@"The selected items contain no files to send."]];
        return;
    }

    NSMutableDictionary<NSString *, NSDictionary *> *descriptions = [NSMutableDictionary dictionaryWithCapacity:fileEntries.count];
    NSMutableDictionary<NSString *, NSURL *> *urlsByID = [NSMutableDictionary dictionaryWithCapacity:fileEntries.count];
    unsigned long long totalBytes = 0;
    for (NSDictionary *entry in fileEntries) {
        NSURL *fileURL = entry[@"url"];
        NSString *fileName = entry[@"name"];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
        if (attributes == nil || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            [self finishWithError:[self errorWithCode:4 message:[NSString stringWithFormat:@"Cannot read %@.", fileURL.lastPathComponent]]];
            return;
        }

        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        totalBytes += size;
        NSString *fileID = [[NSUUID UUID].UUIDString lowercaseString];
        NSString *modified = [self timestampForDate:attributes[NSFileModificationDate]];
        NSString *checksum = self.settingsStore.createChecksums ? [self sha256ForURL:fileURL] : nil;
        if (self.settingsStore.createChecksums && checksum.length == 0) {
            [self finishWithError:[self errorWithCode:4 message:[NSString stringWithFormat:@"Could not read %@ to calculate its checksum.", fileURL.lastPathComponent]]];
            return;
        }
        descriptions[fileID] = @{
            @"id": fileID,
            @"fileName": fileName.length > 0 ? fileName : @"File",
            @"size": @(size),
            @"fileType": [self mimeTypeForExtension:fileURL.pathExtension],
            @"sha256": checksum ?: [NSNull null],
            @"preview": [NSNull null],
            @"metadata": @{ @"modified": modified.length > 0 ? modified : [NSNull null] }
        };
        if (self.pendingMessage.length > 0 && fileEntries.count == 1) {
            NSMutableDictionary *messageFile = [descriptions[fileID] mutableCopy];
            messageFile[@"fileType"] = @"text";
            messageFile[@"preview"] = [[self.pendingMessage dataUsingEncoding:NSUTF8StringEncoding] length] <= 16384
                ? self.pendingMessage : [NSNull null];
            descriptions[fileID] = messageFile;
        }
        if ([self usesLegacyRoutes]) {
            NSMutableDictionary *legacyDescription = [descriptions[fileID] mutableCopy];
            id checksumValue = legacyDescription[@"sha256"];
            [legacyDescription removeObjectForKey:@"sha256"];
            if ([checksumValue isKindOfClass:[NSString class]]) legacyDescription[@"hash"] = checksumValue;
            NSString *mimeType = legacyDescription[@"fileType"];
            if ([mimeType hasPrefix:@"image/"]) legacyDescription[@"fileType"] = @"image";
            else if ([mimeType hasPrefix:@"video/"]) legacyDescription[@"fileType"] = @"video";
            else if ([mimeType isEqualToString:@"application/pdf"]) legacyDescription[@"fileType"] = @"pdf";
            else if ([mimeType hasPrefix:@"text/"]) legacyDescription[@"fileType"] = @"text";
            else legacyDescription[@"fileType"] = @"other";
            descriptions[fileID] = legacyDescription;
        }
        urlsByID[fileID] = fileURL;
    }
    self.fileDescriptions = descriptions;
    self.fileURLsByID = urlsByID;
    self.totalBytes = totalBytes;
    if (self.filesHandler) self.filesHandler(descriptions.allValues);

    if ([device.protocol isEqualToString:@"webrtc"]) {
        if (!self.webRTCBridge) {
            [self finishWithError:[self errorWithCode:15 message:NSLocalizedString(@"WebRTC is not connected.", nil)]];
            return;
        }
        NSMutableArray *metadata = [NSMutableArray array];
        NSMutableDictionary *paths = [NSMutableDictionary dictionary];
        for (NSString *fileID in descriptions) {
            NSMutableDictionary *file = [descriptions[fileID] mutableCopy];
            for (NSString *key in [file.allKeys copy]) if (file[key] == [NSNull null]) [file removeObjectForKey:key];
            [metadata addObject:file];
            paths[fileID] = urlsByID[fileID].path;
        }
        self.sessionID = [NSUUID UUID].UUIDString.lowercaseString;
        self.acceptedFileIDs = @[];
        NSString *fingerprint = [device.fingerprint hasPrefix:@"webrtc:"] ? device.fingerprint : @"";
        [self.webRTCBridge sendCommand:@{@"action": @"send", @"sessionId": self.sessionID, @"peerId": device.host,
                                       @"files": metadata, @"paths": paths, @"pin": self.settingsStore.sendPIN ?: @"",
                                       @"fingerprint": fingerprint}];
    } else {
        self.localInfo = [self localDeviceInfo];
        [self registerWithTarget];
    }
}

- (void)performRequestWithMethod:(NSString *)method
                            path:(NSString *)path
                      queryItems:(NSArray<NSURLQueryItem *> *)queryItems
                         headers:(NSDictionary<NSString *, NSString *> *)headers
                            body:(NSData *)body
                         fileURL:(NSURL *)fileURL
                        fileSize:(unsigned long long)fileSize
                        progress:(LSHTTPExchangeProgress)progress
                      completion:(LSHTTPExchangeCompletion)completion {
    NSURL *url = [self URLForPath:path queryItems:queryItems];
    if (url == nil) {
        if (completion) completion(0, nil, nil, [self errorWithCode:9 message:@"Could not build the HTTP request URL."]);
        return;
    }
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *requestTarget = components.percentEncodedPath ?: path;
    if (components.percentEncodedQuery.length > 0) requestTarget = [requestTarget stringByAppendingFormat:@"?%@", components.percentEncodedQuery];
    __block LSHTTPExchange *exchange = nil;
    exchange = [[LSHTTPExchange alloc] initWithHost:self.targetDevice.host
                                               port:self.targetDevice.port
                                             secure:[self.targetDevice.protocol isEqualToString:@"https"]
                                    identityManager:self.identityManager
                                expectedFingerprint:self.targetDevice.fingerprint
                                   allowFirstContact:self.allowFirstContactPin
                                connectionTimeout:self.connectionTimeout
                                             method:method
                                              target:requestTarget
                                            headers:headers
                                               body:body
                                            fileURL:fileURL
                                           fileSize:fileSize
                                            progress:progress
                                          completion:^(NSInteger statusCode, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (self.activeExchange == exchange) self.activeExchange = nil;
        if (completion) completion(statusCode, responseBody, peerFingerprint, error);
    }];
    if (self.probeCompletion) exchange.requestTimeout = MAX(2.0, self.connectionTimeout);
    self.activeExchange = exchange;
    [exchange start];
}

- (void)registerWithTarget {
    NSMutableArray<NSURLQueryItem *> *query = [NSMutableArray array];
    if (!self.usesLegacyRoutes && self.settingsStore.sendPIN.length > 0) [query addObject:[NSURLQueryItem queryItemWithName:@"pin" value:self.settingsStore.sendPIN]];
    NSData *body = [NSJSONSerialization dataWithJSONObject:self.localInfo options:0 error:nil];
    if (body == nil) {
        [self finishWithError:[self errorWithCode:5 message:@"Could not prepare the device registration request."]];
        return;
    }
    NSMutableDictionary *headers = [@{@"Content-Type": @"application/json"} mutableCopy];
    if (!self.usesLegacyRoutes && self.settingsStore.sendPIN.length > 0) headers[@"X-LocalSend-Pin"] = self.settingsStore.sendPIN;
    __weak typeof(self) weakSelf = self;
    NSString *registerPath = [self usesLegacyRoutes] ? @"/api/localsend/v1/register" : @"/api/localsend/v2/register";
    [self performRequestWithMethod:@"POST" path:registerPath queryItems:query headers:headers body:body fileURL:nil fileSize:0 progress:nil completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (weakSelf.cancelled) return;
        NSError *connectionError = error;
        if (!connectionError && status != 200) {
            connectionError = [NSError errorWithDomain:NSURLErrorDomain code:status
                userInfo:@{NSLocalizedDescriptionKey: @"The peer rejected the connection registration."}];
        }
        [weakSelf.discoveryService recordOutboundConnectionToDevice:weakSelf.targetDevice error:error];
        if (error) { [weakSelf finishWithError:error]; return; }
        if (status != 200) { [weakSelf finishWithError:[weakSelf errorWithCode:status message:@"The destination rejected registration."]]; return; }
        [weakSelf prepareUpload];
    }];
}

- (void)prepareUpload {
    NSDictionary *payload = @{
        @"info": self.localInfo,
        @"files": self.fileDescriptions
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (body == nil) {
        [self finishWithError:[self errorWithCode:6 message:@"Could not prepare the file transfer request."]];
        return;
    }
    NSMutableDictionary *headers = [@{@"Content-Type": @"application/json"} mutableCopy];
    if (!self.usesLegacyRoutes && self.settingsStore.sendPIN.length > 0) headers[@"X-LocalSend-Pin"] = self.settingsStore.sendPIN;
    __weak typeof(self) weakSelf = self;
    NSString *preparePath = [self usesLegacyRoutes] ? @"/api/localsend/v1/send-request" : @"/api/localsend/v2/prepare-upload";
    [self performRequestWithMethod:@"POST" path:preparePath queryItems:nil headers:headers body:body fileURL:nil fileSize:0 progress:nil completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (weakSelf.cancelled) return;
        if (error) { [weakSelf finishWithError:error]; return; }
        if (status == 204) { [weakSelf finishWithError:nil]; return; }
        if (status != 200) {
            NSString *message = status == 403 ? @"The destination declined the transfer." : [NSString stringWithFormat:@"The destination returned HTTP %ld.", (long)status];
            [weakSelf finishWithError:[weakSelf errorWithCode:status message:message]];
            return;
        }
        NSDictionary *result = [NSJSONSerialization JSONObjectWithData:responseBody options:0 error:nil];
        if (![result isKindOfClass:[NSDictionary class]]) result = nil;
        NSString *sessionID = [result[@"sessionId"] isKindOfClass:[NSString class]] ? result[@"sessionId"] : nil;
        NSDictionary *tokens = nil;
        if (weakSelf.usesLegacyRoutes) {
            NSMutableDictionary *legacyTokens = [NSMutableDictionary dictionary];
            for (NSString *fileID in result) {
                if ([result[fileID] isKindOfClass:[NSString class]]) legacyTokens[fileID] = result[fileID];
            }
            tokens = legacyTokens;
        } else {
            tokens = [result[@"files"] isKindOfClass:[NSDictionary class]] ? result[@"files"] : nil;
        }
        if (tokens.count == 0 || (!weakSelf.usesLegacyRoutes && sessionID.length == 0)) {
            [weakSelf finishWithError:[weakSelf errorWithCode:7 message:@"The destination returned an invalid transfer response."]];
            return;
        }
        for (NSString *fileID in tokens) {
            if (!weakSelf.fileURLsByID[fileID] || ![tokens[fileID] isKindOfClass:[NSString class]] ||
                ![tokens[fileID] length]) {
                [weakSelf finishWithError:[weakSelf errorWithCode:7 message:NSLocalizedString(@"The destination returned an invalid transfer response.", nil)]];
                return;
            }
        }
        weakSelf.sessionID = sessionID ?: @"";
        weakSelf.fileTokens = tokens;
        weakSelf.acceptedFileIDs = [[tokens allKeys] sortedArrayUsingSelector:@selector(compare:)];
        unsigned long long acceptedBytes = 0;
        for (NSString *fileID in weakSelf.acceptedFileIDs) acceptedBytes += [weakSelf.fileDescriptions[fileID][@"size"] unsignedLongLongValue];
        weakSelf.totalBytes = acceptedBytes;
        if (weakSelf.filesHandler) weakSelf.filesHandler([weakSelf.fileDescriptions objectsForKeys:weakSelf.acceptedFileIDs notFoundMarker:@{}]);
        [weakSelf reportProgressSentBytes:0 completedFiles:0];
        [weakSelf uploadNextFile];
    }];
}

- (void)uploadNextFile {
    if (self.cancelled) return;
    if (self.currentFileIndex >= self.acceptedFileIDs.count) {
        [self finishWithError:nil];
        return;
    }
    NSString *fileID = self.acceptedFileIDs[self.currentFileIndex];
    NSString *token = self.fileTokens[fileID];
    NSDictionary *description = self.fileDescriptions[fileID];
    NSURL *fileURL = self.fileURLsByID[fileID];
    if (fileURL == nil || token.length == 0 || description == nil) {
        [self finishWithError:[self errorWithCode:8 message:@"The destination returned an unknown file token."]];
        return;
    }
    NSArray<NSURLQueryItem *> *queryItems = self.usesLegacyRoutes
        ? @[[NSURLQueryItem queryItemWithName:@"fileId" value:fileID], [NSURLQueryItem queryItemWithName:@"token" value:token]]
        : @[[NSURLQueryItem queryItemWithName:@"sessionId" value:self.sessionID], [NSURLQueryItem queryItemWithName:@"fileId" value:fileID], [NSURLQueryItem queryItemWithName:@"token" value:token]];
    unsigned long long size = [description[@"size"] unsignedLongLongValue];
    __weak typeof(self) weakSelf = self;
    NSString *uploadPath = self.usesLegacyRoutes ? @"/api/localsend/v1/send" : @"/api/localsend/v2/upload";
    [self performRequestWithMethod:@"POST" path:uploadPath queryItems:queryItems headers:@{@"Content-Type": @"application/octet-stream"} body:nil fileURL:fileURL fileSize:size progress:^(unsigned long long sentBytes) {
        if (weakSelf.cancelled || weakSelf.finished) return;
        if (weakSelf.fileProgressHandler) weakSelf.fileProgressHandler(fileID, sentBytes, NO);
        [weakSelf reportProgressSentBytes:weakSelf.completedBytes + sentBytes completedFiles:weakSelf.currentFileIndex];
    } completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (weakSelf.cancelled) return;
        if (error) { [weakSelf finishWithError:error]; return; }
        if (status == 204 && weakSelf.pendingMessage.length > 0) {
            weakSelf.pendingMessage = nil;
            if (weakSelf.fileProgressHandler) weakSelf.fileProgressHandler(fileID, size, YES);
            [weakSelf reportProgressSentBytes:size completedFiles:1];
            [weakSelf finishWithError:nil];
            return;
        }
        if (status != 200) {
            [weakSelf finishWithError:[weakSelf errorWithCode:status message:[NSString stringWithFormat:@"The destination could not save %@ (HTTP %ld).", fileURL.lastPathComponent, (long)status]]];
            return;
        }
        weakSelf.completedBytes += size;
        weakSelf.currentFileIndex++;
        if (weakSelf.fileProgressHandler) weakSelf.fileProgressHandler(fileID, size, YES);
        [weakSelf reportProgressSentBytes:weakSelf.completedBytes completedFiles:weakSelf.currentFileIndex];
        [weakSelf uploadNextFile];
    }];
}

- (NSURL *)URLForPath:(NSString *)path queryItems:(NSArray<NSURLQueryItem *> *)queryItems {
    NSURLComponents *components = [[NSURLComponents alloc] init];
    components.scheme = @"http";
    components.host = @"localhost";
    components.path = path;
    NSMutableArray *parameters = [queryItems mutableCopy] ?: [NSMutableArray array];
    if ([path isEqualToString:@"/api/localsend/v2/prepare-upload"] && self.settingsStore.sendPIN.length > 0) {
        [parameters addObject:[NSURLQueryItem queryItemWithName:@"pin" value:self.settingsStore.sendPIN]];
    }
    components.queryItems = parameters;
    return components.URL;
}

- (NSString *)mimeTypeForExtension:(NSString *)extension {
    NSDictionary *types = @{
        @"txt": @"text/plain",
        @"html": @"text/html",
        @"htm": @"text/html",
        @"json": @"application/json",
        @"pdf": @"application/pdf",
        @"png": @"image/png",
        @"jpg": @"image/jpeg",
        @"jpeg": @"image/jpeg",
        @"gif": @"image/gif",
        @"zip": @"application/zip",
        @"mp3": @"audio/mpeg",
        @"mp4": @"video/mp4"
    };
    return types[extension.lowercaseString] ?: @"application/octet-stream";
}

- (NSString *)sha256ForURL:(NSURL *)url {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    [stream open];
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    uint8_t buffer[128 * 1024];
    NSInteger count = 0;
    while ((count = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        CC_SHA256_Update(&context, buffer, (CC_LONG)count);
    }
    [stream close];
    if (count < 0) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

- (void)sendMessage:(NSString *)message toDevice:(LSDevice *)device progress:(LSHTTPClientProgressHandler)progress completion:(LSHTTPClientCompletionHandler)completion {
    NSData *messageData = [message dataUsingEncoding:NSUTF8StringEncoding];
    if (messageData.length == 0) {
        if (completion) completion([self errorWithCode:11 message:@"Enter a message before sending."]);
        return;
    }
    NSURL *temporaryDirectory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"LocalSendEC-%@", [NSUUID UUID].UUIDString]] isDirectory:YES];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:temporaryDirectory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
        if (completion) completion(error);
        return;
    }
    NSURL *messageURL = [temporaryDirectory URLByAppendingPathComponent:@"message.txt"];
    if (![messageData writeToURL:messageURL options:NSDataWritingAtomic error:&error]) {
        [[NSFileManager defaultManager] removeItemAtURL:temporaryDirectory error:nil];
        if (completion) completion(error);
        return;
    }
    self.pendingMessage = message;
    __weak typeof(self) weakSelf = self;
    [self sendFiles:@[messageURL] toDevice:device progress:progress completion:^(NSError *sendError) {
        [[NSFileManager defaultManager] removeItemAtURL:temporaryDirectory error:nil];
        weakSelf.pendingMessage = nil;
        if (completion) completion(sendError);
    }];
}

- (void)probeHost:(NSString *)host port:(NSUInteger)port completion:(void (^)(LSDevice *, NSError *))completion {
    LSDevice *target = [[LSDevice alloc] initWithAnnouncement:@{@"alias": host, @"fingerprint": @"", @"port": @(port), @"protocol": self.settingsStore.encryptionEnabled ? @"https" : @"http", @"deviceType": @"desktop", @"version": @"2.2"} host:host];
    [self beginProbeToDevice:target allowFirstContact:YES completion:completion];
}

- (void)registerAnnouncedDevice:(LSDevice *)device completion:(void (^)(LSDevice *, NSError *))completion {
    if (![device.protocol isEqualToString:@"http"] && ![device.protocol isEqualToString:@"https"]) {
        if (completion) completion(nil, [self errorWithCode:13 message:@"The announced device uses an unsupported protocol."]);
        return;
    }
    [self beginProbeToDevice:device allowFirstContact:NO completion:completion];
}

- (void)beginProbeToDevice:(LSDevice *)device allowFirstContact:(BOOL)allowFirstContact completion:(void (^)(LSDevice *, NSError *))completion {
    if (self.sending) {
        if (completion) completion(nil, [self errorWithCode:12 message:@"A transfer is already running."]);
        return;
    }
    if ([device.protocol isEqualToString:@"https"] &&
        (self.identityManager.identity == NULL || self.identityManager.fingerprint.length == 0)) {
        if (completion) completion(nil, [self errorWithCode:3 message:@"The secure device identity is unavailable."]);
        return;
    }
    self.sending = YES;
    self.finished = NO;
    self.cancelled = NO;
    self.allowFirstContactPin = allowFirstContact;
    self.connectionTimeout = MAX(0.1, (NSTimeInterval)self.settingsStore.discoveryTimeout / 1000.0);
    if (!allowFirstContact) self.connectionTimeout = MAX(2.0, self.connectionTimeout);
    self.probeCompletion = completion;
    self.targetDevice = device;
    self.localInfo = [self localDeviceInfo];
    NSData *body = [NSJSONSerialization dataWithJSONObject:self.localInfo options:0 error:nil];
    if (body == nil) {
        [self finishProbeWithDevice:nil error:[self errorWithCode:13 message:@"Could not prepare the device connection test."]];
        return;
    }
    BOOL legacy = [device.version isEqualToString:@"1.0"];
    __weak typeof(self) weakSelf = self;
    NSString *registerPath = legacy ? @"/api/localsend/v1/register" : @"/api/localsend/v2/register";
    [self performRequestWithMethod:@"POST" path:registerPath queryItems:nil headers:@{@"Content-Type": @"application/json"} body:body fileURL:nil fileSize:0 progress:nil completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (!legacy && !error && status == 404) { [weakSelf probeLegacyHost:device.host port:device.port]; return; }
        if (error) { [weakSelf finishProbeWithDevice:nil error:error]; return; }
        if (status != 200) { [weakSelf finishProbeWithDevice:nil error:[weakSelf errorWithCode:status message:@"The destination rejected the connection test."]]; return; }
        NSDictionary *info = [NSJSONSerialization JSONObjectWithData:responseBody options:0 error:nil];
        if (![info isKindOfClass:[NSDictionary class]]) { [weakSelf finishProbeWithDevice:nil error:[weakSelf errorWithCode:13 message:@"The destination returned invalid device information."]]; return; }
        NSMutableDictionary *announcement = [info mutableCopy];
        announcement[@"port"] = @(device.port);
        announcement[@"protocol"] = device.protocol;
        announcement[@"version"] = device.version.length ? device.version : (legacy ? @"1.0" : @"2.2");
        announcement[@"fingerprint"] = peerFingerprint ?: announcement[@"fingerprint"] ?: device.fingerprint ?: @"";
        LSDevice *confirmed = [[LSDevice alloc] initWithAnnouncement:announcement host:device.host];
        [weakSelf.discoveryService recordOutboundConnectionToDevice:confirmed error:nil];
        [weakSelf finishProbeWithDevice:confirmed error:nil];
    }];
}

- (void)probeLegacyHost:(NSString *)host port:(NSUInteger)port {
    NSString *localFingerprint = self.localInfo[@"fingerprint"] ?: @"";
    NSArray *query = @[[NSURLQueryItem queryItemWithName:@"fingerprint" value:localFingerprint]];
    __weak typeof(self) weakSelf = self;
    [self performRequestWithMethod:@"GET" path:@"/api/localsend/v1/info" queryItems:query headers:nil body:nil fileURL:nil fileSize:0 progress:nil completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        if (error) { [weakSelf finishProbeWithDevice:nil error:error]; return; }
        if (status != 200) { [weakSelf finishProbeWithDevice:nil error:[weakSelf errorWithCode:status message:@"The legacy device did not return its device information."]]; return; }
        NSDictionary *info = [NSJSONSerialization JSONObjectWithData:responseBody options:0 error:nil];
        if (![info isKindOfClass:[NSDictionary class]] || ![info[@"alias"] isKindOfClass:[NSString class]]) {
            [weakSelf finishProbeWithDevice:nil error:[weakSelf errorWithCode:13 message:@"The legacy device returned invalid device information."]];
            return;
        }
        NSMutableDictionary *announcement = [info mutableCopy];
        NSString *version = [info[@"version"] isKindOfClass:[NSString class]] ? info[@"version"] : @"1.0";
        if (![version isEqualToString:@"1.0"] && ![version hasPrefix:@"2."]) {
            [weakSelf finishProbeWithDevice:nil error:[weakSelf errorWithCode:13 message:@"The device returned an unsupported protocol version."]];
            return;
        }
        announcement[@"version"] = version;
        announcement[@"port"] = @(port);
        announcement[@"protocol"] = weakSelf.targetDevice.protocol ?: @"http";
        NSString *claimed = [info[@"fingerprint"] isKindOfClass:[NSString class]] ? info[@"fingerprint"] : nil;
        announcement[@"fingerprint"] = peerFingerprint ?: claimed ?: [NSString stringWithFormat:@"legacy:%@:%lu", host, (unsigned long)port];
        LSDevice *device = [[LSDevice alloc] initWithAnnouncement:announcement host:host];
        [weakSelf.discoveryService recordOutboundConnectionToDevice:device error:nil];
        [weakSelf finishProbeWithDevice:device error:nil];
    }];
}

- (void)finishProbeWithDevice:(LSDevice *)device error:(NSError *)error {
    self.sending = NO;
    self.activeExchange = nil;
    self.allowFirstContactPin = NO;
    self.connectionTimeout = 10.0;
    void (^completion)(LSDevice *, NSError *) = self.probeCompletion;
    self.probeCompletion = nil;
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(device, error); });
}

- (NSString *)timestampForDate:(NSDate *)date {
    if (date == nil) {
        return @"";
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    return [formatter stringFromDate:date];
}

- (void)reportProgressSentBytes:(unsigned long long)sentBytes completedFiles:(NSUInteger)completedFiles {
    LSHTTPClientProgressHandler progress = self.progressHandler;
    if (progress) {
        NSUInteger totalFiles = self.acceptedFileIDs.count;
        unsigned long long totalBytes = self.totalBytes;
        dispatch_async(dispatch_get_main_queue(), ^{
            progress(completedFiles, totalFiles, sentBytes, totalBytes);
        });
    }
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:LSHTTPClientErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"The transfer failed."}];
}

- (void)finishWithError:(NSError *)error {
    if (self.finished) {
        return;
    }
    self.finished = YES;
    self.sending = NO;
    LSHTTPExchange *activeExchange = self.activeExchange;
    self.activeExchange = nil;
    [activeExchange cancel];

    LSHTTPClientCompletionHandler completion = self.completionHandler;
    self.completionHandler = nil;
    self.progressHandler = nil;
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(error);
        });
    }
}

- (void)cancel {
    if (!self.sending) {
        return;
    }
    if ([self.targetDevice.protocol isEqualToString:@"webrtc"]) {
        [self.webRTCBridge sendCommand:@{@"action": @"cancel", @"sessionId": self.sessionID}];
        return;
    }
    self.cancelled = YES;
    LSHTTPExchange *activeExchange = self.activeExchange;
    self.activeExchange = nil;
    [activeExchange cancel];
    NSError *cancelError = [self errorWithCode:10 message:@"The transfer was cancelled."];
    if (self.targetDevice == nil || (self.sessionID.length == 0 && !self.usesLegacyRoutes)) {
        [self finishWithError:cancelError];
        return;
    }
    NSArray<NSURLQueryItem *> *query = self.usesLegacyRoutes ? @[] : @[[NSURLQueryItem queryItemWithName:@"sessionId" value:self.sessionID]];
    NSString *cancelPath = self.usesLegacyRoutes ? @"/api/localsend/v1/cancel" : @"/api/localsend/v2/cancel";
    [self performRequestWithMethod:@"POST" path:cancelPath queryItems:query headers:nil body:nil fileURL:nil fileSize:0 progress:nil completion:^(NSInteger status, NSData *responseBody, NSString *peerFingerprint, NSError *error) {
        [self finishWithError:cancelError];
    }];
}

- (BOOL)cancelFromPeerAtHost:(NSString *)host fingerprint:(NSString *)fingerprint sessionID:(NSString *)sessionID {
    if (!self.sending || self.cancelled || ![self.sessionID isEqualToString:sessionID] ||
        ![self.targetDevice.host isEqualToString:host]) return NO;
    if ([self.targetDevice.protocol isEqualToString:@"https"] &&
        (!fingerprint.length || [self.targetDevice.fingerprint caseInsensitiveCompare:fingerprint] != NSOrderedSame)) return NO;
    self.cancelled = YES;
    [self finishWithError:[self errorWithCode:NSURLErrorCancelled message:@"The recipient cancelled the transfer."]];
    return YES;
}

- (void)notifyDevice:(LSDevice *)device ofCancelledSession:(NSString *)sessionID {
    self.targetDevice = device;
    NSArray *query = self.usesLegacyRoutes ? @[] : @[[NSURLQueryItem queryItemWithName:@"sessionId" value:sessionID]];
    NSString *path = self.usesLegacyRoutes ? @"/api/localsend/v1/cancel" : @"/api/localsend/v2/cancel";
    [self performRequestWithMethod:@"POST" path:path queryItems:query
                           headers:nil body:nil fileURL:nil fileSize:0 progress:nil completion:nil];
}

- (void)handleWebRTCEvent:(NSDictionary *)event {
    if (!self.sending || ![self.targetDevice.protocol isEqualToString:@"webrtc"] ||
        ![event[@"sessionId"] isEqualToString:self.sessionID]) return;
    NSString *kind = event[@"event"];
    if ([kind isEqualToString:@"selected_files"]) {
        NSArray *fileIDs = event[@"fileIds"];
        if (self.filesHandler && [fileIDs isKindOfClass:[NSArray class]])
            self.filesHandler([self.fileDescriptions objectsForKeys:fileIDs notFoundMarker:@{}]);
    } else if ([kind isEqualToString:@"sent_file"]) {
        NSString *fileID = event[@"fileId"];
        if (self.fileURLsByID[fileID] && ![self.acceptedFileIDs containsObject:fileID]) {
            self.acceptedFileIDs = [self.acceptedFileIDs arrayByAddingObject:fileID];
            self.currentFileIndex++;
            if (self.fileProgressHandler) self.fileProgressHandler(fileID, [self.fileDescriptions[fileID][@"size"] unsignedLongLongValue], YES);
        }
    } else if ([kind isEqualToString:@"progress"]) {
        NSUInteger count = [event[@"count"] unsignedIntegerValue];
        NSUInteger completed = [event[@"completed"] unsignedIntegerValue];
        unsigned long long bytes = [event[@"bytes"] unsignedLongLongValue];
        unsigned long long total = [event[@"total"] unsignedLongLongValue];
        NSString *fileID = event[@"fileId"];
        if (self.fileProgressHandler && fileID.length && self.fileDescriptions[fileID])
            self.fileProgressHandler(fileID, [event[@"fileBytes"] unsignedLongLongValue], NO);
        if (self.progressHandler) self.progressHandler(completed, count, bytes, total);
    } else if ([kind isEqualToString:@"finished"]) {
        NSString *message = event[@"error"];
        if ([event[@"status"] isEqual:@"declined"]) message = NSLocalizedString(@"The recipient has rejected the request.", nil);
        if ([event[@"status"] isEqual:@"cancelled"]) message = NSLocalizedString(@"Transfer cancelled", nil);
        [self finishWithError:message.length ? [self errorWithCode:15 message:message] : nil];
    }
}

- (void)webRTCDisconnected {
    if (self.sending && [self.targetDevice.protocol isEqualToString:@"webrtc"]) {
        [self finishWithError:[self errorWithCode:15 message:NSLocalizedString(@"WebRTC disconnected.", nil)]];
    }
}

@end
