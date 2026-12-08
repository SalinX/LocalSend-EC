#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LSSettingsStore : NSObject

@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, copy) NSString *httpFingerprint;
@property (nonatomic, assign) NSUInteger port;
@property (nonatomic, assign) NSUInteger webPort;
@property (nonatomic, assign) BOOL encryptionEnabled;
@property (nonatomic, readonly) BOOL usesHTTPS;
@property (nonatomic, readonly) BOOL usesWebHTTPS;
@property (nonatomic, copy) NSString *destination;
@property (nonatomic, copy, nullable) NSString *receivePIN;
@property (nonatomic, copy, nullable) NSString *sendPIN;
@property (nonatomic, assign) BOOL quickSave;
@property (nonatomic, assign) BOOL quickSaveFromFavorites;
@property (nonatomic, assign) BOOL saveHistory;
@property (nonatomic, assign) BOOL verifyChecksums;
@property (nonatomic, assign) BOOL createChecksums;
@property (nonatomic, assign) BOOL autoFinish;
@property (nonatomic, assign) BOOL sendMode;
@property (nonatomic, assign) BOOL minimizeToDock;
@property (nonatomic, assign) BOOL startAtLogin;
@property (nonatomic, assign) BOOL startHidden;
@property (nonatomic, assign) BOOL saveWindowPlacement;
@property (nonatomic, assign) BOOL alwaysOnTop;
@property (nonatomic, copy) NSString *accentName;
@property (nonatomic, copy) NSString *webMode;
@property (nonatomic, assign) BOOL webEncryptionEnabled;
@property (nonatomic, copy, nullable) NSString *webPIN;
@property (nonatomic, assign) BOOL shareViaLinkAutoAccept;
@property (nonatomic, assign) BOOL receiveViaLinkAutoAccept;
@property (nonatomic, copy) NSString *deviceType;
@property (nonatomic, copy) NSString *deviceModel;
@property (nonatomic, copy) NSString *multicastGroup;
@property (nonatomic, assign) NSUInteger discoveryTimeout;
@property (nonatomic, copy) NSString *interfaceFilterMode;
@property (nonatomic, copy) NSArray<NSString *> *interfaceFilters;
@property (nonatomic, assign) BOOL webRTCEnabled;
@property (nonatomic, copy) NSString *signalingServer;
@property (nonatomic, copy) NSString *stunServer;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *favorites;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *history;

+ (instancetype)sharedStore;
- (void)save;
- (void)addHistoryEntry:(NSDictionary<NSString *, id> *)entry;
- (BOOL)allowsInterfaceNamed:(NSString *)name addresses:(NSArray<NSString *> *)addresses;
- (NSArray<NSDictionary *> *)activeNetworkInterfaces;

@end

NS_ASSUME_NONNULL_END
