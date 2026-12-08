#import <Cocoa/Cocoa.h>
#import "LSDiscoveryService.h"
#import "LSHTTPServer.h"
#import "LSIdentityManager.h"
#import "LSSettingsStore.h"

@interface LSMainWindowController : NSWindowController <LSDiscoveryServiceDelegate, LSHTTPServerDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSSplitViewDelegate, NSTextFieldDelegate>
- (instancetype)initWithDiscoveryService:(LSDiscoveryService *)discoveryService httpServer:(LSHTTPServer *)httpServer identityManager:(LSIdentityManager *)identityManager settingsStore:(LSSettingsStore *)settingsStore;
- (void)showSectionNamed:(NSString *)section;
- (void)showSendSection:(id)sender;
- (void)showReceiveSection:(id)sender;
- (void)showHistorySection:(id)sender;
- (void)showTroubleshooting:(id)sender;
- (void)openLocalSendHelp:(id)sender;
- (void)addFilesToSelection:(NSArray<NSURL *> *)files;
- (void)addFromClipboard:(id)sender;
- (void)clearSendSelection:(id)sender;
- (void)scheduleSubnetScan;
@end
