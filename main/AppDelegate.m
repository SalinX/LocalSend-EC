#import "AppDelegate.h"
#import "LSDiscoveryService.h"
#import "LSHTTPServer.h"
#import "LSIdentityManager.h"
#import "LSMainWindowController.h"
#import "LSSettingsStore.h"

@interface AppDelegate ()
@property (nonatomic, strong) LSDiscoveryService *discoveryService;
@property (nonatomic, strong) LSHTTPServer *httpServer;
@property (nonatomic, strong) LSMainWindowController *windowController;
@property (nonatomic, strong) LSSettingsStore *settingsStore;
@property (nonatomic, strong) NSMutableArray<NSURL *> *filesToOpen;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSString *deviceName = [[NSHost currentHost] localizedName];
    if (deviceName.length == 0) {
        deviceName = @"Mac";
    }

    NSError *identityError = nil;
    if (![[LSIdentityManager sharedManager] loadOrCreateIdentity:&identityError]) {
        NSLog(@"LocalSend TLS identity is unavailable (%ld): %@", (long)identityError.code, identityError.localizedDescription);
    }

    LSIdentityManager *identityManager = [LSIdentityManager sharedManager];
    self.settingsStore = [LSSettingsStore sharedStore];
    if ([self.settingsStore.deviceName isEqualToString:@""]) self.settingsStore.deviceName = deviceName;
    NSString *discoveryFingerprint = identityManager.fingerprint ?: self.settingsStore.httpFingerprint;
    self.discoveryService = [[LSDiscoveryService alloc] initWithDeviceName:self.settingsStore.deviceName fingerprint:discoveryFingerprint settingsStore:self.settingsStore];
    self.httpServer = [[LSHTTPServer alloc] initWithDeviceName:self.settingsStore.deviceName identityManager:identityManager settingsStore:self.settingsStore];
    self.windowController = [[LSMainWindowController alloc] initWithDiscoveryService:self.discoveryService httpServer:self.httpServer identityManager:identityManager settingsStore:self.settingsStore];
    self.httpServer.delegate = self.windowController;
    [self installMainMenu];
    [NSApp setServicesProvider:self];
    if (self.filesToOpen.count) [self.windowController addFilesToSelection:self.filesToOpen];
    self.filesToOpen = nil;
    BOOL startHidden = self.settingsStore.startAtLogin && self.settingsStore.startHidden;
    if (!startHidden) [self.windowController showWindow:self];
    NSError *serverError = nil;
    if ([self.httpServer start:&serverError]) {
        [self.discoveryService start];
        [self.windowController scheduleSubnetScan];
    } else {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = NSLocalizedString(@"LocalSend could not start its secure receiver.", nil);
        alert.informativeText = serverError.localizedDescription ?: NSLocalizedString(@"The network port may already be in use.", nil);
        alert.alertStyle = NSWarningAlertStyle;
        [alert addButtonWithTitle:NSLocalizedString(@"OK", nil)];
        [alert beginSheetModalForWindow:self.windowController.window completionHandler:nil];
    }
    [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    [self.windowController.window makeFirstResponder:nil];
    return NSTerminateNow;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.discoveryService stop];
    [self.httpServer stop];
}

- (void)application:(NSApplication *)application openFiles:(NSArray<NSString *> *)filenames {
    NSMutableArray<NSURL *> *files = [NSMutableArray arrayWithCapacity:filenames.count];
    for (NSString *filename in filenames) [files addObject:[NSURL fileURLWithPath:filename]];
    if (self.windowController) [self.windowController addFilesToSelection:files];
    else {
        if (!self.filesToOpen) self.filesToOpen = [NSMutableArray array];
        [self.filesToOpen addObjectsFromArray:files];
    }
    [application replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
}

- (void)sendWithLocalSend:(NSPasteboard *)pasteboard userData:(NSString *)userData error:(NSString **)error {
    NSArray *files = [pasteboard readObjectsForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!files.count) {
        if (error) *error = NSLocalizedString(@"Select files or folders in Finder.", nil);
        return;
    }
    [self.windowController addFilesToSelection:files];
    [self.windowController showSendSection:self];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)installMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@""];

    NSMenuItem *applicationMenuItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    NSMenu *applicationMenu = [[NSMenu alloc] initWithTitle:@"LocalSend EC"];
    NSMenuItem *aboutItem = [applicationMenu addItemWithTitle:NSLocalizedString(@"About LocalSend EC", nil) action:@selector(showAbout:) keyEquivalent:@""];
    aboutItem.target = self;
    [applicationMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *preferencesItem = [applicationMenu addItemWithTitle:NSLocalizedString(@"Preferences…", nil) action:@selector(showSettings:) keyEquivalent:@","];
    preferencesItem.target = self;
    [applicationMenu addItem:[NSMenuItem separatorItem]];
    [applicationMenu addItemWithTitle:NSLocalizedString(@"Quit LocalSend EC", nil) action:@selector(terminate:) keyEquivalent:@"q"];
    applicationMenuItem.submenu = applicationMenu;
    [mainMenu addItem:applicationMenuItem];

    NSMenuItem *fileMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"File", nil) action:nil keyEquivalent:@""];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"File", nil)];
    NSMenuItem *chooseFilesItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Choose Files to Send…", nil) action:@selector(chooseFiles:) keyEquivalent:@"o"];
    chooseFilesItem.target = self.windowController;
    NSMenuItem *messageItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Send Message…", nil) action:@selector(composeMessage:) keyEquivalent:@"n"];
    messageItem.target = self.windowController;
    NSMenuItem *clipboardItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Add from Clipboard", nil) action:@selector(addFromClipboard:) keyEquivalent:@"V"];
    clipboardItem.target = self.windowController;
    NSMenuItem *clearItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Clear Selection", nil) action:@selector(clearSendSelection:) keyEquivalent:@""];
    clearItem.target = self.windowController;
    NSMenuItem *addressItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Connect by Address…", nil) action:@selector(connectByAddress:) keyEquivalent:@"l"];
    addressItem.target = self.windowController;
    NSMenuItem *browserItem = [fileMenu addItemWithTitle:NSLocalizedString(@"Browser Sharing", nil) action:nil keyEquivalent:@""];
    NSMenu *browserMenu = [[NSMenu alloc] initWithTitle:browserItem.title];
    [browserMenu addItemWithTitle:NSLocalizedString(@"Share Selected Files via Link…", nil) action:@selector(enableWebDownload:) keyEquivalent:@""].target = self.windowController;
    [browserMenu addItemWithTitle:NSLocalizedString(@"Receive Files from Browser…", nil) action:@selector(enableWebReceive:) keyEquivalent:@""].target = self.windowController;
    [browserMenu addItemWithTitle:NSLocalizedString(@"Stop Browser Sharing", nil) action:@selector(disableWebShare:) keyEquivalent:@""].target = self.windowController;
    browserItem.submenu = browserMenu;
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:NSLocalizedString(@"Close Window", nil) action:@selector(performClose:) keyEquivalent:@"w"];
    fileMenuItem.submenu = fileMenu;
    [mainMenu addItem:fileMenuItem];

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Edit", nil) action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"Edit", nil)];
    [editMenu addItemWithTitle:NSLocalizedString(@"Undo", nil) action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:NSLocalizedString(@"Redo", nil) action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:NSLocalizedString(@"Cut", nil) action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:NSLocalizedString(@"Copy", nil) action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:NSLocalizedString(@"Paste", nil) action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:NSLocalizedString(@"Select All", nil) action:@selector(selectAll:) keyEquivalent:@"a"];
    editMenuItem.submenu = editMenu;
    [mainMenu addItem:editMenuItem];

    NSMenuItem *viewMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"View", nil) action:nil keyEquivalent:@""];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"View", nil)];
    NSMenuItem *sendItem = [viewMenu addItemWithTitle:NSLocalizedString(@"Send", nil) action:@selector(showSendSection:) keyEquivalent:@"1"];
    sendItem.target = self.windowController;
    NSMenuItem *receiveItem = [viewMenu addItemWithTitle:NSLocalizedString(@"Receive", nil) action:@selector(showReceiveSection:) keyEquivalent:@"2"];
    receiveItem.target = self.windowController;
    NSMenuItem *historyItem = [viewMenu addItemWithTitle:NSLocalizedString(@"History", nil) action:@selector(showHistorySection:) keyEquivalent:@"3"];
    historyItem.target = self.windowController;
    NSMenuItem *transfersItem = [viewMenu addItemWithTitle:NSLocalizedString(@"Transfers", nil) action:@selector(showTransfersSection:) keyEquivalent:@"4"];
    transfersItem.target = self.windowController;
    NSMenuItem *favoritesItem = [viewMenu addItemWithTitle:NSLocalizedString(@"Favorites", nil) action:@selector(showFavoritesSection:) keyEquivalent:@"5"];
    favoritesItem.target = self.windowController;
    [viewMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *refreshItem = [viewMenu addItemWithTitle:NSLocalizedString(@"Refresh Nearby Devices", nil) action:@selector(refreshDevices:) keyEquivalent:@"r"];
    refreshItem.target = self.windowController;
    [viewMenu addItem:[NSMenuItem separatorItem]];
    [viewMenu addItemWithTitle:NSLocalizedString(@"Troubleshooting and Diagnostics…", nil) action:@selector(showMoreSection:) keyEquivalent:@""].target = self.windowController;
    viewMenuItem.submenu = viewMenu;
    [mainMenu addItem:viewMenuItem];

    NSMenuItem *helpMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Help", nil) action:nil keyEquivalent:@""];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"Help", nil)];
    NSMenuItem *troubleshootingItem = [helpMenu addItemWithTitle:NSLocalizedString(@"Troubleshooting", nil) action:@selector(showTroubleshooting:) keyEquivalent:@"?"];
    troubleshootingItem.target = self.windowController;
    NSMenuItem *documentationItem = [helpMenu addItemWithTitle:NSLocalizedString(@"LocalSend Help", nil) action:@selector(openLocalSendHelp:) keyEquivalent:@""];
    documentationItem.target = self.windowController;
    helpMenuItem.submenu = helpMenu;

    NSMenuItem *windowMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Window", nil) action:nil keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"Window", nil)];
    [windowMenu addItemWithTitle:NSLocalizedString(@"Minimize", nil) action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:NSLocalizedString(@"Zoom", nil) action:@selector(performZoom:) keyEquivalent:@""];
    windowMenuItem.submenu = windowMenu;
    [mainMenu addItem:windowMenuItem];
    [mainMenu addItem:helpMenuItem];
    [[NSApplication sharedApplication] setWindowsMenu:windowMenu];

    [NSApplication sharedApplication].mainMenu = mainMenu;
}

- (void)showSettings:(id)sender {
    [self.windowController showSectionNamed:@"Settings"];
    [self.windowController showWindow:sender];
}

- (void)showAbout:(id)sender {
    [self.windowController showSectionNamed:@"About"];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)hasVisibleWindows {
    if (!hasVisibleWindows) {
        [self.windowController showWindow:self];
    }
    return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return NO;
}

@end
