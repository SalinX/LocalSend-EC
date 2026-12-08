#import <Foundation/Foundation.h>

@class LSHTTPServer;
@class LSIdentityManager;
@class LSSettingsStore;

typedef NS_ENUM(NSInteger, LSReceiveState) {
    LSReceiveStateActive,
    LSReceiveStateFinished,
    LSReceiveStateCancelled,
    LSReceiveStateFailed
};

typedef void (^LSFileRequestDecision)(NSSet<NSString *> *acceptedFileIDs, NSString *destination);

@protocol LSHTTPServerDelegate <NSObject>
- (void)httpServer:(LSHTTPServer *)server
confirmIncomingTransferFrom:(NSDictionary *)senderInfo
              files:(NSDictionary<NSString *, NSDictionary *> *)files
          requestID:(NSString *)requestID browserDownload:(BOOL)browserDownload
         completion:(LSFileRequestDecision)completion;
- (void)httpServer:(LSHTTPServer *)server didReceiveTextMessage:(NSString *)message fromSender:(NSDictionary *)senderInfo;
- (void)httpServer:(LSHTTPServer *)server didSaveFileAtURL:(NSURL *)fileURL fileInfo:(NSDictionary *)fileInfo fromSender:(NSDictionary *)senderInfo;
@optional
- (void)httpServer:(LSHTTPServer *)server didWithdrawRequest:(NSString *)requestID;
- (void)httpServer:(LSHTTPServer *)server didUpdateReceiveSession:(NSString *)sessionID
       senderInfo:(NSDictionary *)senderInfo files:(NSDictionary<NSString *, NSDictionary *> *)files
     receivedBytesByFile:(NSDictionary<NSString *, NSNumber *> *)receivedBytesByFile
    completedFiles:(NSSet<NSString *> *)completedFiles destination:(NSString *)destination state:(LSReceiveState)state;
- (void)httpServer:(LSHTTPServer *)server peerAtHost:(NSString *)host fingerprint:(NSString *)fingerprint cancelledSession:(NSString *)sessionID;
- (void)httpServer:(LSHTTPServer *)server didRegisterDevice:(NSDictionary *)info atHost:(NSString *)host;
@end

@interface LSHTTPServer : NSObject

@property (nonatomic, weak) id<LSHTTPServerDelegate> delegate;
@property (nonatomic, readonly, getter=isRunning) BOOL running;

- (instancetype)initWithDeviceName:(NSString *)deviceName identityManager:(LSIdentityManager *)identityManager settingsStore:(LSSettingsStore *)settingsStore;
- (BOOL)start:(NSError **)error;
- (void)stop;
- (void)updateDeviceName:(NSString *)deviceName;
- (void)setSharedFiles:(NSArray<NSURL *> *)files;
- (NSURL *)uniqueDestinationURLForFileName:(NSString *)fileName destination:(NSString *)destination;
- (void)cancelReceiveSession:(NSString *)sessionID;
- (NSArray<NSDictionary<NSString *, id> *> *)httpLogEntries;
- (void)clearHTTPLog;

@end
