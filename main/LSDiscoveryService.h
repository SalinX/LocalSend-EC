#import <Foundation/Foundation.h>

@class LSDevice;
@class LSDiscoveryService;
@class LSSettingsStore;

@protocol LSDiscoveryServiceDelegate <NSObject>
- (void)discoveryService:(LSDiscoveryService *)service didUpdateDevices:(NSArray<LSDevice *> *)devices;
@end

@interface LSDiscoveryService : NSObject

@property (nonatomic, weak) id<LSDiscoveryServiceDelegate> delegate;
@property (nonatomic, copy, readonly) NSString *deviceName;
@property (nonatomic, copy, readonly) NSString *fingerprint;

- (instancetype)initWithDeviceName:(NSString *)deviceName fingerprint:(NSString *)fingerprint settingsStore:(LSSettingsStore *)settingsStore;
- (void)start;
- (void)stop;
- (void)announce;
- (void)updateDeviceName:(NSString *)deviceName;
- (void)updateFingerprint:(NSString *)fingerprint;
- (void)rememberRegisteredDevice:(NSDictionary *)info atHost:(NSString *)host;
- (void)recordOutboundConnectionToDevice:(LSDevice *)device error:(NSError *)error;
- (void)recordInboundConnectionFromDevice:(LSDevice *)device;
- (NSArray<NSDictionary<NSString *, id> *> *)discoveryLogEntries;
- (NSArray<NSDictionary<NSString *, id> *> *)deviceLogEntriesForFingerprint:(NSString *)fingerprint;
- (void)clearDiscoveryLog;

@end
