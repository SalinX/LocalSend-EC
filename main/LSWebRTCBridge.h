#import <Foundation/Foundation.h>

@class LSSettingsStore;

@interface LSWebRTCBridge : NSObject
@property (nonatomic, copy) void (^eventHandler)(NSDictionary *event);
- (instancetype)initWithSettings:(LSSettingsStore *)settings;
- (void)start;
- (void)stop;
- (void)sendCommand:(NSDictionary *)command;
- (void)updateTrustedDevices;
@end
