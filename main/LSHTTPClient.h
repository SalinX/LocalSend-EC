#import <Foundation/Foundation.h>

@class LSDevice;
@class LSDiscoveryService;
@class LSIdentityManager;
@class LSSettingsStore;
@class LSWebRTCBridge;

NS_ASSUME_NONNULL_BEGIN

typedef void (^LSHTTPClientProgressHandler)(NSUInteger completedFiles,
                                            NSUInteger totalFiles,
                                            unsigned long long sentBytes,
                                            unsigned long long totalBytes);

typedef void (^LSHTTPClientCompletionHandler)(NSError * _Nullable error);
typedef void (^LSHTTPClientFilesHandler)(NSArray<NSDictionary *> *files);
typedef void (^LSHTTPClientFileProgressHandler)(NSString *fileID, unsigned long long bytes, BOOL completed);

@interface LSHTTPClient : NSObject

@property (nonatomic, copy, readonly) NSArray<NSURL *> *completedFileURLs;
@property (nonatomic, weak, nullable) LSWebRTCBridge *webRTCBridge;
@property (nonatomic, weak, nullable) LSDiscoveryService *discoveryService;
@property (nonatomic, copy, nullable) LSHTTPClientFilesHandler filesHandler;
@property (nonatomic, copy, nullable) LSHTTPClientFileProgressHandler fileProgressHandler;
- (instancetype)initWithIdentityManager:(LSIdentityManager *)identityManager deviceName:(NSString *)deviceName settingsStore:(LSSettingsStore *)settingsStore;
- (void)sendFiles:(NSArray<NSURL *> *)files
         toDevice:(LSDevice *)device
         progress:(LSHTTPClientProgressHandler)progress
       completion:(LSHTTPClientCompletionHandler)completion;
- (void)sendMessage:(NSString *)message
           toDevice:(LSDevice *)device
           progress:(LSHTTPClientProgressHandler)progress
         completion:(LSHTTPClientCompletionHandler)completion;
- (void)probeHost:(NSString *)host
             port:(NSUInteger)port
       completion:(void (^)(LSDevice * _Nullable device, NSError * _Nullable error))completion;
- (void)registerAnnouncedDevice:(LSDevice *)device
                      completion:(void (^)(LSDevice * _Nullable device, NSError * _Nullable error))completion;
- (void)cancel;
- (BOOL)cancelFromPeerAtHost:(NSString *)host fingerprint:(nullable NSString *)fingerprint sessionID:(NSString *)sessionID;
- (void)notifyDevice:(LSDevice *)device ofCancelledSession:(NSString *)sessionID;
- (void)handleWebRTCEvent:(NSDictionary *)event;
- (void)webRTCDisconnected;

@end

NS_ASSUME_NONNULL_END
