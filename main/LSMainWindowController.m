#import "LSMainWindowController.h"
#import "LSDevice.h"
#import "LSHTTPClient.h"
#import "LSWebRTCBridge.h"
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <sys/sysctl.h>
#import <math.h>
#import <limits.h>

static const CGFloat LSSidebarWidth = 225.0;
static const CGFloat LSMaximumSidebarWidth = 350.0;
static const CGFloat LSMinimumDetailWidth = 635.0;
static const CGFloat LSTableMinimumRowHeight = 34.0;
static const CGFloat LSTableCellHorizontalPadding = 6.0;
static const CGFloat LSNearbyDeviceRowHeight = 58.0;

static NSString *LSFileSize(unsigned long long bytes);

static NSTextField *LSLabel(NSString *text, NSFont *font, NSColor *color) {
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.stringValue = text ?: @"";
    field.font = font ?: [NSFont systemFontOfSize:13];
    field.textColor = color ?: [NSColor controlTextColor];
    field.editable = NO;
    field.selectable = NO;
    field.bezeled = NO;
    field.drawsBackground = NO;
    return field;
}

static NSImage *LSStatusImage(void) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor blackColor] set];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(5.25, 5.25, 7.5, 7.5)] fill];
        for (NSUInteger index = 0; index < 8; index++) {
            CGFloat angle = index * 45.0;
            NSBezierPath *segment = [NSBezierPath bezierPath];
            [segment appendBezierPathWithArcWithCenter:NSMakePoint(9, 9) radius:7
                                           startAngle:angle - 12 endAngle:angle + 12 clockwise:NO];
            segment.lineWidth = 1.55;
            segment.lineCapStyle = NSRoundLineCapStyle;
            [segment stroke];
        }
        return YES;
    }];
    image.template = YES;
    image.accessibilityDescription = @"LocalSend EC";
    return image;
}

static NSString *LSFormattedEndpoint(NSString *host, NSUInteger port) {
    if ([host containsString:@":"] && ![host hasPrefix:@"["]) host = [NSString stringWithFormat:@"[%@]", host];
    return [NSString stringWithFormat:@"%@:%lu", host, (unsigned long)port];
}

static NSString *LSChannelState(LSDeviceChannel *channel) {
    switch (channel.outboundStatus) {
        case LSDeviceChannelOutboundStatusReachable: return NSLocalizedString(@"Reachable", nil);
        case LSDeviceChannelOutboundStatusFailed: return NSLocalizedString(@"Failed", nil);
        default: return NSLocalizedString(@"Not tested", nil);
    }
}

static NSImage *LSDeviceImage(NSString *deviceType) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(48, 48) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        NSBezierPath *path = [NSBezierPath bezierPath];
        path.lineWidth = 2.5;
        path.lineCapStyle = NSRoundLineCapStyle;
        path.lineJoinStyle = NSRoundLineJoinStyle;
        if ([deviceType isEqualToString:@"mobile"]) {
            [path appendBezierPathWithRoundedRect:NSMakeRect(15, 4, 18, 40) xRadius:3 yRadius:3];
            [path moveToPoint:NSMakePoint(21, 39)];
            [path lineToPoint:NSMakePoint(27, 39)];
            [path moveToPoint:NSMakePoint(21, 8)];
            [path lineToPoint:NSMakePoint(27, 8)];
        } else if ([deviceType isEqualToString:@"web"]) {
            [path appendBezierPathWithOvalInRect:NSMakeRect(5, 5, 38, 38)];
            [path appendBezierPathWithOvalInRect:NSMakeRect(16, 5, 16, 38)];
            [path moveToPoint:NSMakePoint(6, 24)];
            [path lineToPoint:NSMakePoint(42, 24)];
            [path moveToPoint:NSMakePoint(10, 14)];
            [path lineToPoint:NSMakePoint(38, 14)];
            [path moveToPoint:NSMakePoint(10, 34)];
            [path lineToPoint:NSMakePoint(38, 34)];
        } else if ([deviceType isEqualToString:@"headless"] || [deviceType isEqualToString:@"server"]) {
            [path appendBezierPathWithRoundedRect:NSMakeRect(5, 7, 38, 34) xRadius:3 yRadius:3];
            [path moveToPoint:NSMakePoint(12, 29)];
            [path lineToPoint:NSMakePoint(17, 24)];
            [path lineToPoint:NSMakePoint(12, 19)];
            [path moveToPoint:NSMakePoint(21, 19)];
            [path lineToPoint:NSMakePoint(30, 19)];
        } else {
            [path appendBezierPathWithRoundedRect:NSMakeRect(9, 11, 30, 26) xRadius:2 yRadius:2];
            [path moveToPoint:NSMakePoint(9, 11)];
            [path lineToPoint:NSMakePoint(5, 5)];
            [path lineToPoint:NSMakePoint(43, 5)];
            [path lineToPoint:NSMakePoint(39, 11)];
            [path closePath];
        }
        [[NSColor blackColor] setStroke];
        [path stroke];
        return YES;
    }];
    image.template = YES;
    return image;
}

@interface LSDeviceCell : NSTableCellView
@property (nonatomic, strong) NSTextField *modelLabel;
@property (nonatomic, strong) NSTextField *deviceNameLabel;
@property (nonatomic, strong) NSImageView *deviceIcon;
@property (nonatomic, strong) NSButton *favoriteButton;
- (void)setDevice:(LSDevice *)device favorite:(BOOL)favorite;
@end

@implementation LSDeviceCell
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.deviceIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.deviceIcon.imageScaling = NSImageScaleProportionallyDown;
    self.deviceIcon.accessibilityElement = NO;
    self.deviceNameLabel = LSLabel(@"", [NSFont systemFontOfSize:16], nil);
    self.modelLabel = LSLabel(@"", [NSFont systemFontOfSize:12], [NSColor secondaryLabelColor]);
    self.favoriteButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    self.favoriteButton.title = @"☆";
    self.favoriteButton.font = [NSFont systemFontOfSize:18];
    self.favoriteButton.bordered = NO;
    self.favoriteButton.buttonType = NSButtonTypeMomentaryChange;
    self.favoriteButton.accessibilityLabel = NSLocalizedString(@"Add to Favorites", nil);
    NSStackView *labels = [NSStackView stackViewWithViews:@[self.deviceNameLabel, self.modelLabel]];
    labels.orientation = NSUserInterfaceLayoutOrientationVertical;
    labels.alignment = NSLayoutAttributeLeading;
    labels.spacing = 3;
    for (NSTextField *label in @[self.deviceNameLabel, self.modelLabel]) {
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.allowsExpansionToolTips = YES;
        [label.widthAnchor constraintLessThanOrEqualToAnchor:labels.widthAnchor].active = YES;
    }
    for (NSView *view in @[self.deviceIcon, labels, self.favoriteButton]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:view];
    }
    [NSLayoutConstraint activateConstraints:@[
        [self.deviceIcon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14],
        [self.deviceIcon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.deviceIcon.widthAnchor constraintEqualToConstant:34],
        [self.deviceIcon.heightAnchor constraintEqualToConstant:34],
        [labels.leadingAnchor constraintEqualToAnchor:self.deviceIcon.trailingAnchor constant:10],
        [labels.trailingAnchor constraintLessThanOrEqualToAnchor:self.favoriteButton.leadingAnchor constant:-10],
        [labels.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.favoriteButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
        [self.favoriteButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.favoriteButton.widthAnchor constraintEqualToConstant:30],
        [self.favoriteButton.heightAnchor constraintEqualToConstant:30]
    ]];
    return self;
}

- (void)setDevice:(LSDevice *)device favorite:(BOOL)favorite {
    self.deviceIcon.image = LSDeviceImage(device.deviceType);
    self.deviceNameLabel.stringValue = device.alias;
    NSDictionary *localizedTypes = @{
        @"mobile": NSLocalizedString(@"Mobile", nil), @"desktop": NSLocalizedString(@"Desktop", nil),
        @"web": NSLocalizedString(@"Web", nil), @"headless": NSLocalizedString(@"Headless", nil),
        @"server": NSLocalizedString(@"Server", nil)
    };
    NSString *displayModel = device.deviceModel.length ? device.deviceModel :
        (localizedTypes[device.deviceType] ?: device.deviceType);
    self.modelLabel.stringValue = displayModel ?: @"";
    self.modelLabel.hidden = !displayModel.length;
    self.accessibilityLabel = displayModel.length ? [NSString stringWithFormat:@"%@, %@", device.alias, displayModel] : device.alias;
    self.favoriteButton.title = favorite ? @"★" : @"☆";
    self.favoriteButton.hidden = !device.fingerprint.length || [device.fingerprint hasPrefix:@"webrtc-session:"];
    self.favoriteButton.accessibilityLabel = NSLocalizedString(favorite ? @"Remove Favorite" : @"Add to Favorites", nil);
}
@end

static NSTextField *LSWrappingLabel(NSString *text, CGFloat width, NSFont *font) {
    NSTextField *field = LSLabel(text, font, [NSColor secondaryLabelColor]);
    field.lineBreakMode = NSLineBreakByWordWrapping;
    field.cell.wraps = YES;
    field.cell.usesSingleLineMode = NO;
    field.preferredMaxLayoutWidth = width;
    [field.widthAnchor constraintEqualToConstant:width].active = YES;
    return field;
}

static NSButton *LSButton(NSString *title, id target, SEL action) {
    NSButton *button = [[NSButton alloc] initWithFrame:NSZeroRect];
    button.title = title;
    button.target = target;
    button.action = action;
    button.bezelStyle = NSBezelStyleRounded;
    return button;
}

static NSStackView *LSControls(NSArray<NSView *> *views) {
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    stack.alignment = NSLayoutAttributeCenterY;
    stack.spacing = 8;
    return stack;
}

static NSTextField *LSSectionHeading(NSString *text) {
    return LSLabel(text, [NSFont boldSystemFontOfSize:13], [NSColor labelColor]);
}

@interface LSFlippedView : NSView
@end

@implementation LSFlippedView
- (BOOL)isFlipped { return YES; }
@end

static NSScrollView *LSScrollForStack(NSStackView *stack, BOOL centered) {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    LSFlippedView *document = [[LSFlippedView alloc] initWithFrame:NSZeroRect];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    [document addSubview:stack];
    NSLayoutConstraint *horizontal = centered ? [stack.centerXAnchor constraintEqualToAnchor:document.centerXAnchor]
                                             : [stack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [document.topAnchor constraintEqualToAnchor:scroll.contentView.topAnchor],
        [document.leadingAnchor constraintEqualToAnchor:scroll.contentView.leadingAnchor],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
        horizontal,
        [stack.topAnchor constraintEqualToAnchor:document.topAnchor constant:2],
        [stack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor]
    ]];
    return scroll;
}

static NSButton *LSCheckbox(NSString *title, id target, SEL action, BOOL value) {
    NSButton *button = [[NSButton alloc] initWithFrame:NSZeroRect];
    button.title = title;
    button.buttonType = NSSwitchButton;
    button.target = target;
    button.action = action;
    button.state = value ? NSOnState : NSOffState;
    return button;
}

static NSImage *LSSidebarImage(NSString *identifier) {
    CGFloat canvas = 18;
    NSSize size = NSMakeSize(canvas, canvas);
    NSImage *image = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect rect) {
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *transform = [NSAffineTransform transform];
    CGFloat side = MIN(NSWidth(rect), NSHeight(rect));
    [transform translateXBy:NSMidX(rect) - side / 2 yBy:NSMidY(rect) - side / 2];
    [transform scaleBy:side / 22.0];
    [transform concat];
    NSBezierPath *path = [NSBezierPath bezierPath];
    path.lineWidth = 1.5;
    path.lineCapStyle = NSRoundLineCapStyle;
    path.lineJoinStyle = NSRoundLineJoinStyle;
    if ([identifier isEqualToString:@"Send"] || [identifier isEqualToString:@"Receive"]) {
        BOOL outgoing = [identifier isEqualToString:@"Send"];
        CGFloat tip = outgoing ? 18 : 8;
        CGFloat tail = outgoing ? 8 : 18;
        [path moveToPoint:NSMakePoint(11, tail)];
        [path lineToPoint:NSMakePoint(11, tip)];
        [path moveToPoint:NSMakePoint(7, 13)];
        [path lineToPoint:NSMakePoint(11, tip)];
        [path lineToPoint:NSMakePoint(15, 13)];
        [path moveToPoint:NSMakePoint(4, 8)];
        [path lineToPoint:NSMakePoint(4, 4)];
        [path lineToPoint:NSMakePoint(18, 4)];
        [path lineToPoint:NSMakePoint(18, 8)];
    } else if ([identifier isEqualToString:@"Settings"]) {
        for (NSUInteger index = 0; index < 3; index++) {
            CGFloat y = 5.5 + index * 5.5;
            CGFloat x = index == 1 ? 8 : 14;
            [path moveToPoint:NSMakePoint(3, y)]; [path lineToPoint:NSMakePoint(x - 2, y)];
            [path moveToPoint:NSMakePoint(x + 2, y)]; [path lineToPoint:NSMakePoint(19, y)];
            [path appendBezierPathWithOvalInRect:NSMakeRect(x - 2, y - 2, 4, 4)];
        }
    }
    [[NSColor blackColor] setStroke];
    [path stroke];
    [NSGraphicsContext restoreGraphicsState];
    return YES;
    }];
    image.template = YES;
    return image;
}

@interface LSTransfer : NSObject
@property (nonatomic, strong) LSHTTPClient *client;
@property (nonatomic, strong) LSDevice *device;
@property (nonatomic, copy) NSString *peer;
@property (nonatomic, copy) NSString *destination;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *status;
@property (nonatomic, copy) NSArray<NSDictionary *> *files;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *fileBytes;
@property (nonatomic, strong) NSMutableSet<NSString *> *completedIDs;
@property (nonatomic, strong) NSDate *startDate;
@property (nonatomic, strong) NSDate *endDate;
@property (nonatomic) NSUInteger completedFiles;
@property (nonatomic) NSUInteger totalFiles;
@property (nonatomic) unsigned long long bytes;
@property (nonatomic) unsigned long long totalBytes;
@property (nonatomic) BOOL message;
@property (nonatomic) BOOL cancelling;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL failed;
@end

@interface LSTransferFileRow : NSView
@property (nonatomic, strong) NSProgressIndicator *progress;
@end
@implementation LSTransferFileRow
@end

@interface LSFileDropWindow : NSWindow <NSDraggingDestination>
@property (nonatomic, copy) void (^receiveFiles)(NSArray<NSURL *> *);
@end

@implementation LSFileDropWindow

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (!(sender.draggingSourceOperationMask & NSDragOperationCopy) || !self.receiveFiles)
        return NSDragOperationNone;
    NSDictionary *options = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    return [sender.draggingPasteboard canReadObjectForClasses:@[[NSURL class]] options:options]
        ? NSDragOperationCopy : NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (!(sender.draggingSourceOperationMask & NSDragOperationCopy) || !self.receiveFiles) return NO;
    NSArray<NSURL *> *files = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!files.count) return NO;
    self.receiveFiles(files);
    return YES;
}

@end

@implementation LSTransfer
- (instancetype)init {
    self = [super init];
    if (self) {
        _files = @[];
        _fileBytes = [NSMutableDictionary dictionary];
        _completedIDs = [NSMutableSet set];
    }
    return self;
}
@end

@interface LSIncomingRequestPanel : NSPanel
@property (nonatomic, copy) NSString *requestID;
@property (nonatomic, copy) NSString *destination;
@property (nonatomic, readonly) NSSet<NSString *> *selectedIDs;
@property (nonatomic, readonly) BOOL pair;
@property (nonatomic, strong) NSButton *acceptButton;
- (instancetype)initWithSender:(NSDictionary *)sender files:(NSDictionary *)files
                       requestID:(NSString *)requestID destination:(NSString *)destination
                 browserDownload:(BOOL)download canPair:(BOOL)canPair;
@end

@interface LSIncomingRequestPanel ()
@property (nonatomic, strong) NSView *summary;
@property (nonatomic, strong) NSView *options;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSTextField *selectionLabel;
@property (nonatomic, strong) NSTextField *destinationLabel;
@property (nonatomic, strong) NSButton *optionsButton;
@property (nonatomic, strong) NSButton *pairButton;
@property (nonatomic, copy) NSDictionary *files;
@property (nonatomic, copy) NSArray<NSButton *> *checks;
@property (nonatomic) BOOL browserDownload;
@end

@implementation LSIncomingRequestPanel

- (instancetype)initWithSender:(NSDictionary *)sender files:(NSDictionary *)files
                       requestID:(NSString *)requestID destination:(NSString *)destination
                 browserDownload:(BOOL)download canPair:(BOOL)canPair {
    self = [super initWithContentRect:NSMakeRect(0, 0, 508, 370) styleMask:NSWindowStyleMaskTitled
        backing:NSBackingStoreBuffered defer:NO];
    if (!self) return nil;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    self.title = NSLocalizedString(download ? @"Browser Download Request" : @"Incoming File Request", nil);
    self.requestID = requestID;
    self.destination = destination;
    self.files = files;
    self.browserDownload = download;

    NSView *content = self.contentView;
    self.summary = [self summaryForSender:sender];
    self.options = [self fileOptionsWithPairing:canPair];
    self.options.hidden = YES;
    self.optionsButton = LSButton(NSLocalizedString(@"Review Files…", nil), self, @selector(toggleOptions:));
    NSButton *decline = LSButton(NSLocalizedString(@"Decline", nil), self, @selector(decline:));
    decline.keyEquivalent = @"\033";
    self.acceptButton = LSButton(NSLocalizedString(download ? @"Allow Download" : @"Accept", nil), self, @selector(accept:));
    self.acceptButton.keyEquivalent = @"\r";
    NSStackView *actions = LSControls(@[decline, self.acceptButton]);
    for (NSView *view in @[self.summary, self.options, self.optionsButton, actions]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:view];
    }
    for (NSView *view in @[self.summary, self.options]) {
        [NSLayoutConstraint activateConstraints:@[
            [view.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
            [view.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22],
            [view.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22],
            [view.bottomAnchor constraintEqualToAnchor:actions.topAnchor constant:-16]
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [self.optionsButton.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22],
        [self.optionsButton.centerYAnchor constraintEqualToAnchor:actions.centerYAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22],
        [actions.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18],
        [actions.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.optionsButton.trailingAnchor constant:12]
    ]];
    self.initialFirstResponder = self.acceptButton;
    [self updateDecision];
    return self;
}

- (NSView *)summaryForSender:(NSDictionary *)sender {
    NSView *view = [[NSView alloc] initWithFrame:NSZeroRect];
    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    NSString *type = [sender[@"deviceType"] isKindOfClass:[NSString class]] ? sender[@"deviceType"] : nil;
    icon.image = LSDeviceImage(type);
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    icon.accessibilityElement = NO;
    [icon.widthAnchor constraintEqualToConstant:58].active = YES;
    [icon.heightAnchor constraintEqualToConstant:58].active = YES;

    NSString *alias = [sender[@"alias"] isKindOfClass:[NSString class]] ? sender[@"alias"] : NSLocalizedString(@"LocalSend device", nil);
    NSTextField *name = LSLabel(alias, [NSFont boldSystemFontOfSize:24], nil);
    name.alignment = NSCenterTextAlignment;
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    name.toolTip = alias;
    NSString *model = [sender[@"deviceModel"] isKindOfClass:[NSString class]] ? sender[@"deviceModel"] : @"";
    NSTextField *modelLabel = LSLabel(model, nil, [NSColor secondaryLabelColor]);
    modelLabel.hidden = !model.length;
    self.summaryLabel = LSLabel(@"", [NSFont systemFontOfSize:14], nil);
    self.summaryLabel.alignment = NSCenterTextAlignment;

    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, name, modelLabel, self.summaryLabel]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 9;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:view.widthAnchor],
        [name.widthAnchor constraintLessThanOrEqualToAnchor:view.widthAnchor]
    ]];
    return view;
}

- (NSView *)fileOptionsWithPairing:(BOOL)canPair {
    NSStackView *options = [[NSStackView alloc] initWithFrame:NSZeroRect];
    options.orientation = NSUserInterfaceLayoutOrientationVertical;
    options.alignment = NSLayoutAttributeLeading;
    options.spacing = 8;
    if (!self.browserDownload) {
        NSButton *choose = LSButton(NSLocalizedString(@"Choose Folder…", nil), self, @selector(chooseFolder:));
        self.destinationLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
        self.destinationLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [self.destinationLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [options addArrangedSubview:LSSectionHeading(NSLocalizedString(@"Save location", nil))];
        NSStackView *destination = LSControls(@[self.destinationLabel, choose]);
        [options addArrangedSubview:destination];
        [destination.widthAnchor constraintLessThanOrEqualToAnchor:options.widthAnchor].active = YES;
    }

    self.selectionLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
    [options addArrangedSubview:LSControls(@[LSSectionHeading(NSLocalizedString(@"Files", nil)), self.selectionLabel])];
    NSStackView *files = [[NSStackView alloc] initWithFrame:NSZeroRect];
    files.orientation = NSUserInterfaceLayoutOrientationVertical;
    files.alignment = NSLayoutAttributeLeading;
    files.spacing = 8;
    files.edgeInsets = NSEdgeInsetsMake(8, 8, 8, 8);
    NSArray<NSString *> *ids = [self.files.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [self.files[a][@"fileName"] localizedStandardCompare:self.files[b][@"fileName"]];
    }];
    NSMutableArray<NSButton *> *checks = [NSMutableArray arrayWithCapacity:ids.count];
    for (NSString *fileID in ids) {
        NSDictionary *file = self.files[fileID];
        NSString *name = file[@"fileName"] ?: NSLocalizedString(@"File", nil);
        NSTextField *label = LSLabel(name, nil, nil);
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        label.toolTip = name;
        [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSTextField *size = LSLabel(LSFileSize([file[@"size"] unsignedLongLongValue]), nil, [NSColor secondaryLabelColor]);
        NSButton *check = LSCheckbox(@"", self, @selector(fileSelectionChanged:), YES);
        check.identifier = fileID;
        check.accessibilityLabel = name;
        NSStackView *row = LSControls(@[check, label, size]);
        [files addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:files.widthAnchor constant:-16].active = YES;
        [checks addObject:check];
    }
    self.checks = checks;
    NSScrollView *scroll = LSScrollForStack(files, NO);
    scroll.borderType = NSBezelBorder;
    [files.trailingAnchor constraintEqualToAnchor:scroll.documentView.trailingAnchor].active = YES;
    [options addArrangedSubview:scroll];
    [scroll.widthAnchor constraintEqualToAnchor:options.widthAnchor].active = YES;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:100].active = YES;
    if (canPair) {
        self.pairButton = LSCheckbox(NSLocalizedString(@"Trust this device for automatic receipt", nil), self,
            @selector(fileSelectionChanged:), NO);
        [options addArrangedSubview:self.pairButton];
    }
    return options;
}

- (NSSet<NSString *> *)selectedIDs {
    NSMutableSet *ids = [NSMutableSet set];
    for (NSButton *check in self.checks) if (check.state == NSOnState) [ids addObject:check.identifier];
    return ids;
}

- (BOOL)pair { return self.pairButton.state == NSOnState; }

- (void)updateDecision {
    NSSet<NSString *> *selected = self.selectedIDs;
    unsigned long long bytes = 0;
    for (NSString *fileID in selected) bytes += [self.files[fileID][@"size"] unsignedLongLongValue];
    NSString *summary = self.browserDownload ? NSLocalizedString(@"Requests %lu shared files · %@", nil) :
        NSLocalizedString(@"Wants to send %lu files · %@", nil);
    if (!self.options.hidden || selected.count != self.files.count)
        summary = NSLocalizedString(@"%lu files selected · %@", nil);
    self.summaryLabel.stringValue = [NSString stringWithFormat:summary, (unsigned long)selected.count, LSFileSize(bytes)];
    self.selectionLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"%lu files selected · %@", nil),
        (unsigned long)selected.count, LSFileSize(bytes)];
    self.destinationLabel.stringValue = [self.destination stringByAbbreviatingWithTildeInPath] ?: @"";
    self.destinationLabel.toolTip = self.destination;
    self.acceptButton.enabled = selected.count > 0;
    self.acceptButton.title = self.browserDownload ? NSLocalizedString(@"Allow Download", nil) :
        (self.pair ? NSLocalizedString(@"Accept and Pair", nil) :
            NSLocalizedString(selected.count == self.files.count ? @"Accept" : @"Accept Selected", nil));
}

- (void)fileSelectionChanged:(id)sender { [self updateDecision]; }

- (void)toggleOptions:(NSButton *)sender {
    BOOL reviewing = self.options.hidden;
    self.options.hidden = !reviewing;
    self.summary.hidden = reviewing;
    sender.title = NSLocalizedString(reviewing ? @"Back to Request" : @"Review Files…", nil);
    [self recalculateKeyViewLoop];
    [self updateDecision];
}

- (void)chooseFolder:(id)sender {
    NSOpenPanel *picker = [NSOpenPanel openPanel];
    picker.canChooseFiles = NO;
    picker.canChooseDirectories = YES;
    picker.canCreateDirectories = YES;
    if (self.destination.length) picker.directoryURL = [NSURL fileURLWithPath:self.destination isDirectory:YES];
    [picker beginSheetModalForWindow:self completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK && picker.URL.isFileURL) {
            self.destination = picker.URL.path;
            [self updateDecision];
        }
    }];
}

- (void)accept:(id)sender {
    if (self.acceptButton.enabled) [self.sheetParent endSheet:self returnCode:NSModalResponseOK];
}

- (void)decline:(id)sender {
    if (self.attachedSheet) [self endSheet:self.attachedSheet returnCode:NSModalResponseCancel];
    [self.sheetParent endSheet:self returnCode:NSModalResponseCancel];
}

@end

@interface LSMainWindowController ()
- (NSStackView *)verticalControlStack;
- (void)updateTransferDisplay;
- (void)applyPendingServiceChanges;
- (void)saveSettingsField:(NSTextField *)field;
- (void)settingsDidChangeReceiver:(BOOL)receiver webRTC:(BOOL)webRTC;
- (void)showTransfer:(LSTransfer *)transfer;
- (NSArray<NSDictionary *> *)sortedTransferFiles:(NSArray<NSDictionary *> *)files;
- (LSDevice *)deviceWithReachableChannel:(LSDevice *)device;
- (void)showLocalDeviceDetails:(id)sender;
- (void)openReceiveFolder:(id)sender;
- (void)revealHistoryItem:(id)sender;
- (NSInteger)historyRowForSender:(id)sender;
- (void)buildMorePage;
- (void)enableWebDownload:(id)sender;
- (void)enableWebReceive:(id)sender;
- (void)disableWebShare:(id)sender;
- (void)refreshDevices:(id)sender;
- (void)composeMessage:(id)sender;
- (void)connectByAddress:(id)sender;
- (void)favoriteSelectedDevice:(id)sender;
- (void)showDeviceDetails:(id)sender;
@property (nonatomic, strong) LSDiscoveryService *discoveryService;
@property (nonatomic, strong) LSHTTPServer *httpServer;
@property (nonatomic, strong) LSWebRTCBridge *webRTC;
@property (nonatomic, copy) NSArray<LSDevice *> *lanDevices;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LSDevice *> *webRTCPeers;
@property (nonatomic, copy) NSString *webRTCReceiveID;
@property (nonatomic, copy) NSDictionary *webRTCReceiveSender;
@property (nonatomic, strong) LSIncomingRequestPanel *incomingRequestPanel;
@property (nonatomic, copy) NSString *pendingMessage;
@property (nonatomic, strong) NSTextField *settingsMulticastGroup;
@property (nonatomic, strong) NSTextField *settingsDeviceModel;
@property (nonatomic, strong) NSButton *receiverButton;
@property (nonatomic, strong) NSButton *restartReceiverButton;
@property (nonatomic, strong) NSButton *webEncryptionCheckbox;
@property (nonatomic, assign) BOOL receiverPaused;
@property (nonatomic, assign) BOOL subnetScanScheduled;
@property (nonatomic, assign) BOOL subnetScanRequestedByRefresh;
@property (nonatomic, assign) BOOL subnetScanInProgress;
@property (nonatomic, assign) BOOL shareFilesAfterSelection;
@property (nonatomic, assign) NSUInteger networkRestartGeneration;
@property (nonatomic, copy) NSString *pendingDeviceSelection;
@property (nonatomic, strong) LSIdentityManager *identityManager;
@property (nonatomic, strong) LSSettingsStore *settingsStore;
@property (nonatomic, strong) NSArray<LSDevice *> *devices;
@property (nonatomic, copy) NSArray<NSURL *> *pendingFileURLs;
@property (nonatomic, strong) NSArray<NSString *> *sidebarItems;
@property (nonatomic, copy) NSString *currentSection;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *diagnostics;
@property (nonatomic, strong) NSTableView *sidebarTableView;
@property (nonatomic, strong) NSTableView *deviceTableView;
@property (nonatomic, strong) NSTableView *selectionTableView;
@property (nonatomic, strong) NSTableView *favoritesTableView;
@property (nonatomic, strong) NSTableView *historyTableView;
@property (nonatomic, strong) NSTableView *diagnosticTableView;
@property (nonatomic, strong) NSTableView *httpLogTableView;
@property (nonatomic, strong) NSTableView *discoveryTableView;
@property (nonatomic, strong) NSTableView *discoveryLogTableView;
@property (nonatomic, strong) NSButton *removeHistoryButton;
@property (nonatomic, strong) NSView *pageHost;
@property (nonatomic, strong) NSView *footerRow;
@property (nonatomic, strong) NSLayoutConstraint *footerHeight;
@property (nonatomic, strong) NSLayoutConstraint *headingHeight;
@property (nonatomic, strong) NSLayoutConstraint *headingLeading;
@property (nonatomic, strong) NSLayoutConstraint *headingCenter;
@property (nonatomic, strong) NSLayoutConstraint *subtitleHeight;
@property (nonatomic, strong) NSButton *backButton;
@property (nonatomic, strong) NSVisualEffectView *sidebarBackground;
@property (nonatomic, strong) NSTextField *selectedContents;
@property (nonatomic, strong) NSTextField *emptyDevicesLabel;
@property (nonatomic, strong) NSTextField *receiverStateLabel;
@property (nonatomic, strong) NSTextField *receiverCodeLabel;
@property (nonatomic, strong) NSTextField *receiverNameLabel;
@property (nonatomic, strong) NSButton *receivePageToggle;
@property (nonatomic, strong) NSPopover *receiveDetailsPopover;
@property (nonatomic, strong) NSTextField *destinationLabel;
@property (nonatomic, strong) NSArray<NSView *> *advancedSettingsViews;
@property (nonatomic, strong) NSButton *advancedSettingsToggle;
@property (nonatomic, strong) NSScrollView *selectionScroll;
@property (nonatomic, strong) NSLayoutConstraint *selectionHeight;
@property (nonatomic, strong) NSStackView *selectionSources;
@property (nonatomic, strong) NSPopUpButton *addSelectionPopup;
@property (nonatomic, strong) NSButton *removeSelectionButton;
@property (nonatomic, strong) NSButton *clearSelectionButton;
@property (nonatomic, copy) NSString *transferReturnSection;
@property (nonatomic, copy) NSString *troubleshootingHome;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *sendButton;
@property (nonatomic, strong) NSButton *cancelButton;
@property (nonatomic, copy) NSArray<LSTransfer *> *outgoingTransfers;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LSTransfer *> *incomingTransfers;
@property (nonatomic, strong) LSTransfer *displayedTransfer;
@property (nonatomic, strong) NSArray<NSDictionary *> *displayedFiles;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LSTransferFileRow *> *transferFileRows;
@property (nonatomic, strong) NSStackView *transferFilesStack;
@property (nonatomic, strong) NSScrollView *transferFilesScroll;
@property (nonatomic, strong) NSPopUpButton *transferPicker;
@property (nonatomic, strong) NSTextField *transferProgressLabel;
@property (nonatomic, strong) NSTextField *transferStatusLabel;
@property (nonatomic, strong) NSTextField *transferDetailsLabel;
@property (nonatomic, strong) NSProgressIndicator *totalTransferProgress;
@property (nonatomic, strong) NSButton *transferActionButton;
@property (nonatomic, strong) NSTimer *transferDisplayTimer;
@property (nonatomic) BOOL showTransferDetails;
@property (nonatomic) BOOL needsReceiverRestart;
@property (nonatomic) BOOL needsWebRTCRestart;
@property (nonatomic, strong) NSTimer *autoFinishTimer;
@property (nonatomic, strong) NSTextField *settingsDeviceName;
@property (nonatomic, strong) NSTextField *settingsLanguageStatus;
@property (nonatomic, strong) NSTextField *settingsPort;
@property (nonatomic, strong) NSTextField *settingsWebPort;
@property (nonatomic, strong) NSTextField *settingsDiscoveryTimeout;
@property (nonatomic, strong) NSSecureTextField *settingsReceivePIN;
@property (nonatomic, strong) NSSecureTextField *settingsSendPIN;
@property (nonatomic, strong) NSSecureTextField *settingsWebPIN;
@property (nonatomic, strong) NSPopUpButton *settingsWebMode;
@property (nonatomic, strong) NSPopUpButton *settingsDeviceTypePopup;
@property (nonatomic, strong) NSPopUpButton *settingsSendModePopup;
@property (nonatomic, strong) NSPopUpButton *accentPopup;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSButton *quickSaveCheckbox;
@property (nonatomic, strong) NSButton *quickSaveFavoritesCheckbox;
@property (nonatomic, strong) NSButton *selectedFavoriteAddressButton;
@property (nonatomic, strong) NSButton *saveHistoryCheckbox;
@property (nonatomic, strong) NSButton *verifyChecksumCheckbox;
@property (nonatomic, strong) NSButton *createChecksumCheckbox;
@property (nonatomic, strong) NSButton *autoFinishCheckbox;
@property (nonatomic, strong) NSButton *encryptionCheckbox;
@property (nonatomic, strong) NSButton *alwaysOnTopCheckbox;
@property (nonatomic, strong) NSButton *minimizeCheckbox;
@property (nonatomic, strong) NSButton *saveWindowPlacementCheckbox;
@property (nonatomic, strong) NSButton *shareLinkAutoAcceptCheckbox;
@property (nonatomic, strong) NSButton *receiveLinkAutoAcceptCheckbox;
@property (nonatomic, strong) NSButton *webRTCCheckbox;
@property (nonatomic, strong) NSButton *loginItemCheckbox;
@property (nonatomic, strong) NSButton *loginHiddenCheckbox;
@property (nonatomic, strong) NSTextField *signalingField;
@property (nonatomic, strong) NSTextField *stunField;
@property (nonatomic, assign) BOOL sending;
@property (nonatomic, assign) BOOL probing;
@property (nonatomic, assign) BOOL updatingSidebarSelection;
@property (nonatomic, assign) CGFloat sidebarWidth;
@end

@implementation LSMainWindowController

- (instancetype)initWithDiscoveryService:(LSDiscoveryService *)discoveryService httpServer:(LSHTTPServer *)httpServer identityManager:(LSIdentityManager *)identityManager settingsStore:(LSSettingsStore *)settingsStore {
    LSFileDropWindow *window = [[LSFileDropWindow alloc] initWithContentRect:NSMakeRect(0, 0, 980, 660) styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable) backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (self) {
        _discoveryService = discoveryService;
        _httpServer = httpServer;
        _identityManager = identityManager;
        _settingsStore = settingsStore;
        _discoveryService.delegate = self;
        _httpServer.delegate = self;
        _outgoingTransfers = @[];
        _incomingTransfers = [NSMutableDictionary dictionary];
        _lanDevices = @[];
        _webRTCPeers = [NSMutableDictionary dictionary];
        _webRTC = [[LSWebRTCBridge alloc] initWithSettings:settingsStore];
        __weak typeof(self) weakSelf = self;
        _webRTC.eventHandler = ^(NSDictionary *event) { [weakSelf handleWebRTCEvent:event]; };
        window.receiveFiles = ^(NSArray<NSURL *> *files) { [weakSelf addFilesToSelection:files]; };
        [window registerForDraggedTypes:@[@"public.file-url", NSFilenamesPboardType]];
        _devices = @[];
        _pendingFileURLs = @[];
        _sidebarItems = @[@"Receive", @"Send", @"Settings"];
        _diagnostics = [NSMutableArray array];
        _currentSection = @"Receive";
        _sidebarWidth = LSSidebarWidth;
        [self configureWindow];
        [self configureStatusItem];
        [self buildInterface];
        [_webRTC start];
        self.window.level = settingsStore.alwaysOnTop ? NSFloatingWindowLevel : NSNormalWindowLevel;
        [self applyAccent];
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf updateReceiverControls]; });
    }
    return self;
}

- (void)configureWindow {
    self.window.title = @"LocalSend EC";
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    self.window.delegate = self;
    self.window.minSize = NSMakeSize(LSSidebarWidth + LSMinimumDetailWidth + 1, 540);
    if (!self.settingsStore.saveWindowPlacement || ![self.window setFrameUsingName:@"LocalSendEC-MainWindow"]) {
        [self.window center];
    } else if (self.window.frame.size.width < self.window.minSize.width || self.window.frame.size.height < self.window.minSize.height) {
        NSRect frame = self.window.frame;
        frame.size.width = MAX(frame.size.width, self.window.minSize.width);
        frame.size.height = MAX(frame.size.height, self.window.minSize.height);
        [self.window setFrame:frame display:NO];
    }
}

- (void)addLoginSettingsToStack:(NSStackView *)stack {
    self.loginItemCheckbox = LSCheckbox(NSLocalizedString(@"Open at login", nil), self, @selector(changeLoginItem:), self.settingsStore.startAtLogin);
    self.loginHiddenCheckbox = LSCheckbox(NSLocalizedString(@"Hide window at login", nil), self, @selector(changeLoginItem:), self.settingsStore.startHidden);
    self.loginHiddenCheckbox.state = self.settingsStore.startHidden ? NSOnState : NSOffState;
    self.loginHiddenCheckbox.enabled = self.settingsStore.startAtLogin;
    [stack addArrangedSubview:self.loginItemCheckbox];
    NSStackView *dependentOption = LSControls(@[self.loginHiddenCheckbox]);
    dependentOption.edgeInsets = NSEdgeInsetsMake(0, 18, 0, 0);
    [stack addArrangedSubview:dependentOption];
}

- (void)changeLoginItem:(id)sender {
    BOOL enable = self.loginItemCheckbox.state == NSOnState;
    BOOL hidden = self.loginHiddenCheckbox.state == NSOnState;
    NSURL *agentDirectory = [[[[NSFileManager defaultManager] URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask] firstObject]
        URLByAppendingPathComponent:@"LaunchAgents" isDirectory:YES];
    NSURL *agentURL = [agentDirectory URLByAppendingPathComponent:@"org.localsend.ec.plist"];
    NSError *error = nil;
    if (enable) {
        [[NSFileManager defaultManager] createDirectoryAtURL:agentDirectory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:&error];
        NSDictionary *agent = @{
            @"Label": @"org.localsend.ec",
            @"ProgramArguments": @[@"/usr/bin/open", hidden ? @"-gj" : @"-g", @"-a", [[NSBundle mainBundle] bundlePath]],
            @"RunAtLoad": @YES,
            @"KeepAlive": @NO
        };
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:agent format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
        if (data && !error) [data writeToURL:agentURL options:NSDataWritingAtomic error:&error];
    } else {
        [[NSFileManager defaultManager] removeItemAtURL:agentURL error:&error];
        if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError) error = nil;
    }
    if (error) {
        self.loginItemCheckbox.state = self.settingsStore.startAtLogin ? NSOnState : NSOffState;
        self.loginHiddenCheckbox.state = self.settingsStore.startHidden ? NSOnState : NSOffState;
        NSAlert *alert = [NSAlert alertWithError:error];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    self.settingsStore.startAtLogin = enable;
    self.settingsStore.startHidden = hidden;
    self.loginHiddenCheckbox.enabled = enable;
}

- (void)configureStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = LSStatusImage();
    self.statusItem.button.toolTip = @"LocalSend EC";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"LocalSend EC"];
    NSMenuItem *show = [menu addItemWithTitle:NSLocalizedString(@"Show LocalSend EC", nil) action:@selector(showMainWindow:) keyEquivalent:@""];
    show.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *send = [menu addItemWithTitle:NSLocalizedString(@"Choose Files to Send…", nil) action:@selector(chooseFiles:) keyEquivalent:@""];
    send.target = self;
    NSMenuItem *receive = [menu addItemWithTitle:NSLocalizedString(@"Receive", nil) action:@selector(showReceiveSection:) keyEquivalent:@""];
    receive.target = self;
    NSMenuItem *announce = [menu addItemWithTitle:NSLocalizedString(@"Refresh Nearby Devices", nil) action:@selector(refreshDevices:) keyEquivalent:@""];
    announce.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [menu addItemWithTitle:NSLocalizedString(@"Quit LocalSend EC", nil) action:@selector(terminate:) keyEquivalent:@""];
    quit.target = NSApp;
    self.statusItem.menu = menu;
}

- (void)showMainWindow:(id)sender {
    [self showWindow:sender];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)showReceiveSection:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    [self showSectionNamed:@"Receive"];
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    [sender makeFirstResponder:nil];
    if (self.settingsStore.minimizeToDock) {
        [sender orderOut:self];
        return NO;
    }
    return YES;
}

- (void)windowDidMove:(NSNotification *)notification {
    if (self.settingsStore.saveWindowPlacement) [self.window saveFrameUsingName:@"LocalSendEC-MainWindow"];
}

- (void)windowDidResize:(NSNotification *)notification {
    if (self.settingsStore.saveWindowPlacement) [self.window saveFrameUsingName:@"LocalSendEC-MainWindow"];
}

- (void)windowDidEndSheet:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ [self applyPendingServiceChanges]; });
}

- (void)buildInterface {
    NSSplitView *split = [[NSSplitView alloc] initWithFrame:self.window.contentView.bounds];
    split.delegate = self;
    split.vertical = YES;
    split.dividerStyle = NSSplitViewDividerStyleThin;
    split.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.window.contentView addSubview:split];
    self.sidebarBackground = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, LSSidebarWidth, 660)];
    self.sidebarBackground.material = NSVisualEffectMaterialSidebar;
    self.sidebarBackground.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    NSRect sidebarFrame = self.sidebarBackground.bounds;
    sidebarFrame.size.height -= 12;
    NSScrollView *sidebarScroll = [[NSScrollView alloc] initWithFrame:sidebarFrame];
    sidebarScroll.hasVerticalScroller = YES;
    sidebarScroll.drawsBackground = NO;
    sidebarScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.sidebarTableView = [[NSTableView alloc] initWithFrame:sidebarScroll.bounds];
    self.sidebarTableView.headerView = nil;
    self.sidebarTableView.rowHeight = 30;
    self.sidebarTableView.backgroundColor = [NSColor clearColor];
    self.sidebarTableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    self.sidebarTableView.selectionHighlightStyle = NSTableViewSelectionHighlightStyleSourceList;
    self.sidebarTableView.dataSource = self;
    self.sidebarTableView.delegate = self;
    self.sidebarTableView.target = self;
    self.sidebarTableView.action = @selector(activateSidebarRow:);
    self.sidebarTableView.accessibilityLabel = NSLocalizedString(@"Sidebar", nil);
    NSTableColumn *sidebarColumn = [[NSTableColumn alloc] initWithIdentifier:@"sidebar"];
    sidebarColumn.width = LSSidebarWidth;
    sidebarColumn.resizingMask = NSTableColumnAutoresizingMask;
    [self.sidebarTableView addTableColumn:sidebarColumn];
    self.sidebarTableView.intercellSpacing = NSMakeSize(0, 0);
    sidebarScroll.documentView = self.sidebarTableView;
    [self.sidebarBackground addSubview:sidebarScroll];
    [split addSubview:self.sidebarBackground];
    NSView *detail = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(split.bounds) - LSSidebarWidth, 660)];
    [split addSubview:detail];
    [split adjustSubviews];
    self.titleLabel = LSLabel(@"", [NSFont boldSystemFontOfSize:20], [NSColor labelColor]);
    self.subtitleLabel = LSLabel(@"", [NSFont systemFontOfSize:13], [NSColor secondaryLabelColor]);
    self.statusLabel = LSLabel(@"", [NSFont systemFontOfSize:12], [NSColor secondaryLabelColor]);
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.pageHost = [[NSView alloc] initWithFrame:NSZeroRect];
    self.footerRow = [[NSView alloc] initWithFrame:NSZeroRect];
    self.pageHost.translatesAutoresizingMaskIntoConstraints = NO;
    self.footerRow.translatesAutoresizingMaskIntoConstraints = NO;
    self.sendButton = LSButton(NSLocalizedString(@"Send", nil), self, @selector(sendFiles:));
    self.sendButton.keyEquivalent = @"\r";
    self.sendButton.enabled = NO;
    self.cancelButton = LSButton(NSLocalizedString(@"Cancel", nil), self, @selector(cancelTransfer:));
    self.cancelButton.enabled = NO;
    self.backButton = LSButton(@"", self, @selector(returnToParentSection:));
    NSStackView *heading = LSControls(@[self.backButton, self.titleLabel]);
    heading.spacing = 12;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray *buttons = @[self.cancelButton, self.sendButton];
    for (NSButton *button in buttons) { button.translatesAutoresizingMaskIntoConstraints = NO; [self.footerRow addSubview:button]; }
    [detail addSubview:heading];
    [detail addSubview:self.subtitleLabel];
    [detail addSubview:self.pageHost];
    [detail addSubview:self.footerRow];
    [self.footerRow addSubview:self.statusLabel];
    self.subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    NSDictionary *views = NSDictionaryOfVariableBindings(heading, _subtitleLabel, _pageHost, _footerRow);
    for (NSString *layout in @[@"H:|-(>=20)-[heading]-(>=20)-|", @"H:|-20-[_subtitleLabel]-20-|",
                              @"H:|-20-[_pageHost]-20-|", @"H:|-20-[_footerRow]-20-|",
                              @"V:|-14-[heading][_subtitleLabel][_pageHost]-12-[_footerRow]-20-|"])
        [detail addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:layout options:0 metrics:nil views:views]];
    self.headingHeight = [heading.heightAnchor constraintEqualToConstant:0];
    self.headingLeading = [heading.leadingAnchor constraintEqualToAnchor:detail.leadingAnchor constant:20];
    self.headingCenter = [heading.centerXAnchor constraintEqualToAnchor:detail.centerXAnchor];
    self.subtitleHeight = [self.subtitleLabel.heightAnchor constraintEqualToConstant:0];
    self.footerHeight = [self.footerRow.heightAnchor constraintEqualToConstant:28];
    [NSLayoutConstraint activateConstraints:@[self.headingHeight, self.subtitleHeight, self.footerHeight]];
    [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.footerRow.leadingAnchor].active = YES;
    [self.statusLabel.centerYAnchor constraintEqualToAnchor:self.footerRow.centerYAnchor].active = YES;
    [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.cancelButton.leadingAnchor constant:-12].active = YES;
    [self.statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSDictionary *buttonViews = @{@"cancel": self.cancelButton, @"send": self.sendButton};
    [self.footerRow addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:[cancel]-8-[send]|" options:0 metrics:nil views:buttonViews]];
    for (NSButton *button in buttons) {
        [button.centerYAnchor constraintEqualToAnchor:self.footerRow.centerYAnchor].active = YES;
    }
    [self.sidebarTableView reloadData];
    [self showSectionNamed:@"Receive" openWindow:NO];
}

- (void)splitView:(NSSplitView *)splitView resizeSubviewsWithOldSize:(NSSize)oldSize {
    if (splitView.subviews.count != 2) return;
    NSView *sidebar = splitView.subviews[0];
    NSView *detail = splitView.subviews[1];
    CGFloat divider = splitView.dividerThickness;
    CGFloat available = NSWidth(splitView.bounds);
    CGFloat maximum = MAX(LSSidebarWidth, MIN(LSMaximumSidebarWidth, available - divider - LSMinimumDetailWidth));
    CGFloat width = MIN(self.sidebarWidth, maximum);
    sidebar.frame = NSMakeRect(0, 0, width, NSHeight(splitView.bounds));
    detail.frame = NSMakeRect(width + divider, 0, MAX(0, available - width - divider), NSHeight(splitView.bounds));
}

- (CGFloat)splitView:(NSSplitView *)splitView constrainMinCoordinate:(CGFloat)value ofSubviewAt:(NSInteger)index {
    return LSSidebarWidth;
}

- (CGFloat)splitView:(NSSplitView *)splitView constrainMaxCoordinate:(CGFloat)value ofSubviewAt:(NSInteger)index {
    return MAX(LSSidebarWidth, MIN(LSMaximumSidebarWidth, NSWidth(splitView.bounds) - LSMinimumDetailWidth - splitView.dividerThickness));
}

- (CGFloat)splitView:(NSSplitView *)splitView constrainSplitPosition:(CGFloat)position ofSubviewAt:(NSInteger)index {
    return MIN(MAX(position, LSSidebarWidth), [self splitView:splitView constrainMaxCoordinate:position ofSubviewAt:index]);
}

- (void)splitViewDidResizeSubviews:(NSNotification *)notification {
    if (NSWidth(self.sidebarBackground.frame) >= LSSidebarWidth)
        self.sidebarWidth = NSWidth(self.sidebarBackground.frame);
}

- (NSTableColumn *)column:(NSString *)identifier title:(NSString *)title width:(CGFloat)width {
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:identifier]; column.title = title; column.width = width; return column;
}

- (NSTableView *)createTableWithColumns:(NSArray<NSDictionary *> *)columns {
    NSTableView *table = [[NSTableView alloc] initWithFrame:NSZeroRect]; table.dataSource = self; table.delegate = self; table.rowHeight = LSTableMinimumRowHeight; table.usesAlternatingRowBackgroundColors = YES;
    for (NSDictionary *item in columns) [table addTableColumn:[self column:item[@"id"] title:item[@"title"] width:[item[@"width"] doubleValue]]];
    return table;
}

- (NSScrollView *)tableScroll:(NSTableView *)table { NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect]; scroll.hasVerticalScroller = YES; scroll.borderType = NSBezelBorder; scroll.documentView = table; return scroll; }
- (void)placePage:(NSView *)view { for (NSView *child in [self.pageHost.subviews copy]) [child removeFromSuperview]; view.translatesAutoresizingMaskIntoConstraints = NO; [self.pageHost addSubview:view]; NSDictionary *views = NSDictionaryOfVariableBindings(view); [self.pageHost addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[view]|" options:0 metrics:nil views:views]]; [self.pageHost addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[view]|" options:0 metrics:nil views:views]]; }
- (NSStackView *)verticalStack { NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect]; stack.orientation = NSUserInterfaceLayoutOrientationVertical; stack.alignment = NSLayoutAttributeLeading; stack.spacing = 8; stack.edgeInsets = NSEdgeInsetsMake(8, 16, 16, 16); return stack; }
- (NSButton *)checkbox:(NSString *)title value:(BOOL)value { return LSCheckbox(title, self, @selector(settingChanged:), value); }

- (NSStackView *)settingsRow:(NSString *)label control:(NSView *)control width:(CGFloat)width {
    NSStackView *row = [[NSStackView alloc] initWithFrame:NSZeroRect];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeFirstBaseline;
    row.spacing = 6;
    NSTextField *labelField = LSLabel(label.length ? [label stringByAppendingString:NSLocalizedString(@"Settings label separator", nil)] : @"", nil, nil);
    labelField.alignment = NSRightTextAlignment;
    labelField.lineBreakMode = NSLineBreakByTruncatingTail;
    [labelField.widthAnchor constraintEqualToConstant:168].active = YES;
    if (label.length && ([control isKindOfClass:[NSTextField class]] || [control isKindOfClass:[NSPopUpButton class]]))
        [control setAccessibilityLabel:label];
    [row addArrangedSubview:labelField];
    if (width > 0) [control.widthAnchor constraintEqualToConstant:width].active = YES;
    [row addArrangedSubview:control];
    return row;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table {
    if (table == self.httpLogTableView) return self.httpServer.httpLogEntries.count;
    if (table == self.discoveryTableView) return [self.settingsStore activeNetworkInterfaces].count;
    if (table == self.discoveryLogTableView) return self.discoveryService.discoveryLogEntries.count;
    if (table == self.selectionTableView) return self.pendingMessage.length ? 1 : self.pendingFileURLs.count;
    if (table == self.sidebarTableView) return self.sidebarItems.count; if (table == self.deviceTableView) return self.devices.count; if (table == self.favoritesTableView) return self.settingsStore.favorites.count; if (table == self.historyTableView) return self.settingsStore.history.count; if (table == self.diagnosticTableView) return self.diagnostics.count; return 0;
}

- (CGFloat)tableView:(NSTableView *)table heightOfRow:(NSInteger)row {
    NSTableColumn *column = nil;
    if (table == self.favoritesTableView) column = [table tableColumnWithIdentifier:@"address"];
    if (column && row >= 0 && row < [self numberOfRowsInTableView:table]) {
        NSString *text = [self tableView:table objectValueForTableColumn:column row:row];
        CGFloat width = MAX(20, column.width - 2 * LSTableCellHorizontalPadding - 6);
        NSRect bounds = [text boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX)
            options:NSStringDrawingUsesLineFragmentOrigin attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13]}];
        return MAX(table.rowHeight, ceil(NSHeight(bounds)) + 14);
    }
    return table.rowHeight;
}

- (void)tableViewColumnDidResize:(NSNotification *)notification {
    NSTableView *table = notification.object;
    if (table != self.favoritesTableView) return;
    [table noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, table.numberOfRows)]];
}
- (id)tableView:(NSTableView *)table objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (table == self.httpLogTableView) {
        NSDictionary *entry = self.httpServer.httpLogEntries[(NSUInteger)row];
        if ([column.identifier isEqualToString:@"date"]) return [NSDateFormatter localizedStringFromDate:entry[@"date"] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        if ([column.identifier isEqualToString:@"host"]) return entry[@"host"] ?: @"";
        if ([column.identifier isEqualToString:@"status"]) return entry[@"status"] ?: @0;
        return entry[@"request"] ?: @"";
    }
    if (table == self.discoveryTableView) {
        NSDictionary *interface = [self.settingsStore activeNetworkInterfaces][(NSUInteger)row];
        if ([column.identifier isEqualToString:@"name"]) return interface[@"name"] ?: @"";
        return [interface[@"addresses"] componentsJoinedByString:@"  "] ?: @"";
    }
    if (table == self.discoveryLogTableView) {
        NSArray *entries = self.discoveryService.discoveryLogEntries;
        if (row < 0 || row >= (NSInteger)entries.count) return @"";
        NSDictionary *entry = entries[(NSUInteger)row];
        if ([column.identifier isEqualToString:@"date"]) return [NSDateFormatter localizedStringFromDate:entry[@"date"] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle];
        return entry[column.identifier] ?: @"";
    }
    if (table == self.selectionTableView) {
        if (self.pendingMessage.length) return [[self.pendingMessage componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject];
        return self.pendingFileURLs[(NSUInteger)row].lastPathComponent;
    }
    if (table == self.sidebarTableView) return NSLocalizedString(self.sidebarItems[(NSUInteger)row], nil);
    if (table == self.deviceTableView) return self.devices[(NSUInteger)row].alias;
    NSDictionary *record = table == self.favoritesTableView ? self.settingsStore.favorites[(NSUInteger)row] : table == self.historyTableView ? self.settingsStore.history[(NSUInteger)row] : self.diagnostics[(NSUInteger)row];
    if ([column.identifier isEqualToString:@"file"] && [record[@"isMessage"] boolValue]) return NSLocalizedString(@"Message", nil);
    if ([column.identifier isEqualToString:@"name"] || [column.identifier isEqualToString:@"file"]) return record[@"alias"] ?: record[@"fileName"] ?: @"";
    if ([column.identifier isEqualToString:@"address"]) {
        if ([record[@"protocol"] isEqualToString:@"webrtc"]) return NSLocalizedString(@"WebRTC", nil);
        NSArray *channels = [record[@"channels"] isKindOfClass:[NSArray class]] ? record[@"channels"] : @[];
        if (!channels.count) return LSFormattedEndpoint(record[@"host"] ?: @"", [record[@"port"] unsignedIntegerValue]);
        NSMutableArray *endpoints = [NSMutableArray arrayWithCapacity:channels.count];
        for (NSDictionary *channel in channels) {
            NSString *protocol = [channel[@"protocol"] isKindOfClass:[NSString class]] ? [channel[@"protocol"] uppercaseString] : @"HTTP";
            [endpoints addObject:[NSString stringWithFormat:@"%@  %@", protocol, LSFormattedEndpoint(channel[@"host"] ?: @"", [channel[@"port"] unsignedIntegerValue])]];
        }
        return [endpoints componentsJoinedByString:@"\n"];
    }
    if ([column.identifier isEqualToString:@"host"]) return [NSString stringWithFormat:@"%@:%@", record[@"host"] ?: @"", record[@"port"] ?: @""];
    if ([column.identifier isEqualToString:@"fingerprint"]) return record[@"fingerprint"] ?: @"";
    if ([column.identifier isEqualToString:@"sender"]) {
        NSString *alias = record[@"senderAlias"] ?: @"";
        return [record[@"direction"] isEqualToString:@"sent"] ? [NSString stringWithFormat:NSLocalizedString(@"To %@", nil), alias] : [NSString stringWithFormat:NSLocalizedString(@"From %@", nil), alias];
    }
    if ([column.identifier isEqualToString:@"date"]) { id date = record[@"date"]; return [date isKindOfClass:[NSDate class]] ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle] : @""; }
    if ([column.identifier isEqualToString:@"message"]) return record[@"message"] ?: @"";
    return @"";
}
- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (table == self.deviceTableView) {
        LSDevice *device = self.devices[(NSUInteger)row];
        LSDeviceCell *cell = [table makeViewWithIdentifier:@"nearby-device" owner:self];
        if (!cell) {
            cell = [[LSDeviceCell alloc] initWithFrame:NSZeroRect];
            cell.identifier = @"nearby-device";
        }
        BOOL favorite = [self.settingsStore.favorites indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger index, BOOL *stop) {
            return [entry[@"fingerprint"] caseInsensitiveCompare:device.fingerprint] == NSOrderedSame;
        }] != NSNotFound;
        cell.favoriteButton.identifier = device.fingerprint.uppercaseString;
        cell.favoriteButton.target = self;
        cell.favoriteButton.action = @selector(toggleFavoriteFromCell:);
        [cell setDevice:device favorite:favorite];
        return cell;
    }
    if (table != self.sidebarTableView) {
        BOOL multiline = table == self.favoritesTableView && [column.identifier isEqualToString:@"address"];
        NSString *identifier = [NSString stringWithFormat:@"cell-%@", column.identifier];
        NSTableCellView *cell = [table makeViewWithIdentifier:identifier owner:self];
        if (!cell) {
            cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, column.width, table.rowHeight)];
            cell.identifier = identifier;
            NSTextField *field = LSLabel(@"", nil, nil);
            field.lineBreakMode = multiline ? NSLineBreakByCharWrapping : NSLineBreakByTruncatingTail;
            field.cell.wraps = multiline;
            field.cell.usesSingleLineMode = !multiline;
            field.allowsExpansionToolTips = YES;
            field.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:field];
            NSLayoutConstraint *trailing = [field.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-LSTableCellHorizontalPadding];
            trailing.priority = NSLayoutPriorityDefaultHigh;
            [NSLayoutConstraint activateConstraints:@[
                [field.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:LSTableCellHorizontalPadding],
                trailing,
                multiline ? [field.topAnchor constraintEqualToAnchor:cell.topAnchor constant:5]
                          : [field.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor]
            ]];
            if (multiline) [field.bottomAnchor constraintEqualToAnchor:cell.bottomAnchor constant:-5].active = YES;
            cell.textField = field;
        }
        cell.textField.stringValue = [[self tableView:table objectValueForTableColumn:column row:row] description] ?: @"";
        return cell;
    }
    NSString *section = self.sidebarItems[(NSUInteger)row];
    NSTableCellView *cell = [table makeViewWithIdentifier:@"sidebar-row" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, column.width, table.rowHeight)];
        cell.identifier = @"sidebar-row";
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(14, 0, 18, 18)];
        NSTextField *field = LSLabel(@"", [NSFont systemFontOfSize:13], nil);
        icon.imageScaling = NSImageScaleProportionallyDown;
        icon.accessibilityElement = NO;
        field.lineBreakMode = NSLineBreakByTruncatingTail;
        field.allowsExpansionToolTips = YES;
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        field.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:icon];
        [cell addSubview:field];
        NSLayoutConstraint *trailing = [field.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-12];
        trailing.priority = NSLayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:14],
            [icon.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:18],
            [icon.heightAnchor constraintEqualToConstant:18],
            [field.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
            trailing,
            [field.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor]
        ]];
        cell.imageView = icon;
        cell.textField = field;
    }
    cell.imageView.image = LSSidebarImage(section);
    cell.textField.stringValue = NSLocalizedString(section, nil);
    return cell;
}

- (void)activateSidebarRow:(NSTableView *)sender {
    NSInteger row = sender.selectedRow;
    if (!self.updatingSidebarSelection && row >= 0 && row < (NSInteger)self.sidebarItems.count)
        [self showSectionNamed:self.sidebarItems[(NSUInteger)row] openWindow:NO];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (notification.object == self.sidebarTableView) {
        [self activateSidebarRow:self.sidebarTableView];
    } else if (notification.object == self.deviceTableView) {
        [self updateSendButton];
    } else if (notification.object == self.historyTableView) {
        self.removeHistoryButton.enabled = self.historyTableView.selectedRow >= 0;
    } else if (notification.object == self.selectionTableView) {
        self.removeSelectionButton.enabled = self.selectionTableView.numberOfSelectedRows > 0;
    } else if (notification.object == self.favoritesTableView) {
        self.selectedFavoriteAddressButton.enabled = self.favoritesTableView.selectedRow >= 0;
    }
}

- (NSString *)parentSectionForSection:(NSString *)section {
    if ([self.sidebarItems containsObject:section]) return nil;
    if ([section isEqualToString:@"History"]) return @"Receive";
    if ([section isEqualToString:@"Favorites"]) return @"Send";
    if ([section isEqualToString:@"Transfers"]) return self.transferReturnSection ?: @"Receive";
    if ([section isEqualToString:@"More"] || [section isEqualToString:@"About"]) return @"Settings";
    if ([section isEqualToString:@"Troubleshooting"]) return self.troubleshootingHome ?: @"More";
    return @"More";
}

- (void)returnToParentSection:(id)sender {
    NSString *parent = [self parentSectionForSection:self.currentSection];
    if (parent) [self showSectionNamed:parent];
}

- (void)showSection:(NSString *)section {
    if ([self.currentSection isEqualToString:@"Settings"] && ![section isEqualToString:@"Settings"])
        [self.window makeFirstResponder:nil];
    [self.transferDisplayTimer invalidate];
    self.transferDisplayTimer = nil;
    if (![section isEqualToString:@"Transfers"]) {
        [self.autoFinishTimer invalidate];
        self.autoFinishTimer = nil;
    }
    BOOL isSend = [section isEqualToString:@"Send"];
    BOOL isReceive = [section isEqualToString:@"Receive"];
    BOOL isSettings = [section isEqualToString:@"Settings"];
    NSString *parent = [self parentSectionForSection:section];
    [self.receiveDetailsPopover close];
    self.currentSection = section;
    self.titleLabel.stringValue = NSLocalizedString(section, nil);
    self.titleLabel.hidden = isReceive || isSend;
    self.backButton.hidden = !parent;
    self.backButton.title = [section isEqualToString:@"Transfers"] ? NSLocalizedString(@"Back", nil) :
        (parent ? [NSString stringWithFormat:NSLocalizedString(@"Back to %@", nil), NSLocalizedString(parent, nil)] : @"");
    self.headingHeight.constant = self.titleLabel.hidden ? 0 : 32;
    self.headingLeading.active = !isSettings;
    self.headingCenter.active = isSettings;
    self.subtitleLabel.stringValue = @"";
    self.statusLabel.stringValue = @"";
    self.statusLabel.toolTip = nil;
    self.sendButton.hidden = !isSend;
    self.cancelButton.hidden = !isSend;
    self.footerHeight.constant = isSend || isSettings ? 28 : 18;
    if (isSend) { self.statusLabel.stringValue = [self deviceCountStatus]; [self buildSendPage]; }
    else if (isReceive) [self buildReceivePage];
    else if ([section isEqualToString:@"Transfers"]) [self buildTransfersPage];
    else if ([section isEqualToString:@"Favorites"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Trusted devices", nil); [self buildFavoritesPage]; }
    else if ([section isEqualToString:@"History"]) { self.subtitleLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"%lu transfer items", nil), (unsigned long)self.settingsStore.history.count]; [self buildHistoryPage]; }
    else if (isSettings) [self buildSettingsPage];
    else if ([section isEqualToString:@"Diagnostics"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Recent network and transfer events", nil); [self buildDiagnosticsPage]; }
    else if ([section isEqualToString:@"Discovery"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Network interfaces and device announcements", nil); [self buildDiscoveryDebugPage]; }
    else if ([section isEqualToString:@"HTTP Logs"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Recent HTTP requests and responses", nil); [self buildHTTPLogsPage]; }
    else if ([section isEqualToString:@"Security"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Local TLS identity and transfer security", nil); [self buildSecurityDebugPage]; }
    else if ([section isEqualToString:@"Troubleshooting"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Common network and transfer issues", nil); [self buildTroubleshootingPage]; }
    else if ([section isEqualToString:@"Debug"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Application runtime information", nil); [self buildDebugPage]; }
    else if ([section isEqualToString:@"More"]) { self.subtitleLabel.stringValue = NSLocalizedString(@"Troubleshooting, diagnostics and app information", nil); [self buildMorePage]; }
    else [self buildAboutPage];
    self.subtitleHeight.constant = self.subtitleLabel.stringValue.length ? 28 : (self.titleLabel.hidden ? 0 : 12);
    [self.window recalculateKeyViewLoop];
    [self updateSendButton];
}

- (NSString *)deviceCountStatus {
    NSUInteger count = self.devices.count;
    return count == 1 ? NSLocalizedString(@"1 device found", nil) : [NSString stringWithFormat:NSLocalizedString(@"%lu devices found", nil), (unsigned long)count];
}

- (void)showSectionNamed:(NSString *)section {
    [self showSectionNamed:section openWindow:YES];
}

- (void)showSectionNamed:(NSString *)section openWindow:(BOOL)openWindow {
    BOOL isTransfers = [section isEqualToString:@"Transfers"];
    if (isTransfers && ![self.currentSection isEqualToString:@"Transfers"])
        self.transferReturnSection = self.currentSection;
    if (openWindow) [self showWindow:self];
    NSString *root = section;
    for (NSString *parent = [self parentSectionForSection:root]; parent; parent = [self parentSectionForSection:root])
        root = parent;
    NSUInteger index = [self.sidebarItems indexOfObject:root];
    if (index != NSNotFound && self.sidebarTableView.selectedRow != (NSInteger)index) {
        self.updatingSidebarSelection = YES;
        [self.sidebarTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:index] byExtendingSelection:NO];
        self.updatingSidebarSelection = NO;
    }
    if (![self.currentSection isEqualToString:section] || !self.pageHost.subviews.count) {
        [self showSection:section];
    } else if (!isTransfers) {
        NSString *parent = [self parentSectionForSection:section];
        if (parent) self.backButton.title = [NSString stringWithFormat:NSLocalizedString(@"Back to %@", nil), NSLocalizedString(parent, nil)];
    }
}

- (void)showSendSection:(id)sender { [self showSectionNamed:@"Send"]; }
- (void)showHistorySection:(id)sender { [self showSectionNamed:@"History"]; }
- (void)showFavoritesSection:(id)sender { [self showSectionNamed:@"Favorites"]; }
- (void)showTransfersSection:(id)sender {
    LSTransfer *transfer = self.displayedTransfer;
    if (!transfer || transfer.finished) {
        for (LSTransfer *candidate in [self availableTransfers]) {
            if (!candidate.finished) { transfer = candidate; break; }
        }
    }
    if (transfer) [self showTransfer:transfer];
    else [self showSectionNamed:@"Transfers"];
}
- (void)showMoreSection:(id)sender { [self showSectionNamed:@"More"]; }

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(revealHistoryItem:)) {
        NSInteger row = [self historyRowForSender:item];
        return row >= 0 && [self.settingsStore.history[(NSUInteger)row][@"path"] length] > 0;
    } else if (item.action == @selector(openHistoryItem:) || item.action == @selector(removeHistoryEntry:)) {
        return [self historyRowForSender:item] >= 0;
    } else if (item.action == @selector(disableWebShare:)) {
        return ![self.settingsStore.webMode isEqualToString:@"disabled"];
    } else if (item.action == @selector(removeSelectedFiles:)) {
        return self.selectionTableView.selectedRow >= 0 || self.selectionTableView.clickedRow >= 0;
    }
    return YES;
}

- (void)buildMorePage {
    NSStackView *stack = [self verticalStack];
    NSButton *(^routeButton)(NSString *, NSString *) = ^NSButton *(NSString *title, NSString *destination) {
        NSButton *button = LSButton(title, self, @selector(openMoreDestination:));
        button.identifier = destination;
        return button;
    };
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"Help", nil))];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Troubleshooting…", nil), self, @selector(showTroubleshooting:))];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"Diagnostics", nil), @"Diagnostics")];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"Device Discovery", nil), @"Discovery")];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"HTTP Logs", nil), @"HTTP Logs")];
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"App", nil))];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"Security", nil), @"Security")];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"Debug", nil), @"Debug")];
    [stack addArrangedSubview:routeButton(NSLocalizedString(@"About", nil), @"About")];
    [self placePage:LSScrollForStack(stack, NO)];
}

- (void)openMoreDestination:(id)sender {
    NSString *section = [sender isKindOfClass:[NSButton class]] ? [(NSButton *)sender identifier] : nil;
    if (section.length) [self showSectionNamed:section];
}

- (void)buildSendPage {
    self.deviceTableView = [self createTableWithColumns:@[
        @{@"id": @"device", @"title": NSLocalizedString(@"Device", nil), @"width": @560}
    ]];
    self.deviceTableView.headerView = nil;
    self.deviceTableView.rowHeight = LSNearbyDeviceRowHeight;
    self.deviceTableView.usesAlternatingRowBackgroundColors = NO;
    self.deviceTableView.gridStyleMask = NSTableViewGridNone;
    self.deviceTableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    self.deviceTableView.intercellSpacing = NSMakeSize(0, 1);
    self.deviceTableView.allowsColumnResizing = NO;
    self.deviceTableView.allowsColumnReordering = NO;
    self.deviceTableView.allowsMultipleSelection = self.settingsStore.sendMode;
    self.deviceTableView.doubleAction = @selector(showDeviceDetails:);
    self.deviceTableView.target = self;
    NSMenu *actions = [[NSMenu alloc] init];
    NSMenuItem *favorite = [actions addItemWithTitle:NSLocalizedString(@"Add to Favorites", nil)
                                             action:@selector(favoriteSelectedDevice:) keyEquivalent:@""];
    favorite.target = self;
    NSMenuItem *details = [actions addItemWithTitle:NSLocalizedString(@"Device Details…", nil)
                                             action:@selector(showDeviceDetails:) keyEquivalent:@""];
    details.target = self;
    self.deviceTableView.menu = actions;
    self.selectionTableView = [self createTableWithColumns:@[
        @{@"id": @"name", @"title": NSLocalizedString(@"Selected Files", nil), @"width": @565}
    ]];
    self.selectionTableView.allowsMultipleSelection = YES;
    NSMenu *selectionActions = [[NSMenu alloc] init];
    NSMenuItem *remove = [selectionActions addItemWithTitle:NSLocalizedString(@"Remove", nil)
        action:@selector(removeSelectedFiles:) keyEquivalent:@""];
    remove.target = self;
    NSMenuItem *clear = [selectionActions addItemWithTitle:NSLocalizedString(@"Clear Selection", nil)
        action:@selector(clearSendSelection:) keyEquivalent:@""];
    clear.target = self;
    self.selectionTableView.menu = selectionActions;

    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    self.selectionTableView.headerView = nil;
    self.selectionTableView.rowHeight = 25;
    self.selectionTableView.accessibilityLabel = NSLocalizedString(@"Selected Files", nil);
    self.selectionTableView.usesAlternatingRowBackgroundColors = NO;
    self.selectionTableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    NSScrollView *selection = [self tableScroll:self.selectionTableView];
    self.selectionScroll = selection;
    NSScrollView *devices = [self tableScroll:self.deviceTableView];
    NSPopUpButton *sendMode = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [sendMode addItemsWithTitles:@[NSLocalizedString(@"Single transfer", nil), NSLocalizedString(@"Multiple recipients", nil), NSLocalizedString(@"Share files for download", nil)]];
    [sendMode selectItemAtIndex:self.settingsStore.sendMode ? 1 : 0];
    sendMode.target = self;
    sendMode.action = @selector(selectSendMode:);
    NSTextField *contentsHeading = LSSectionHeading(NSLocalizedString(@"Selection", nil));
    self.selectedContents = LSLabel(@"", [NSFont systemFontOfSize:11], [NSColor secondaryLabelColor]);
    self.removeSelectionButton = LSButton(NSLocalizedString(@"Remove", nil), self, @selector(removeSelectedFiles:));
    self.removeSelectionButton.enabled = NO;
    self.clearSelectionButton = LSButton(NSLocalizedString(@"Clear Selection", nil), self, @selector(clearSendSelection:));
    self.addSelectionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    [self.addSelectionPopup addItemWithTitle:NSLocalizedString(@"Add", nil)];
    for (NSMenuItem *item in @[
        [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Files…", nil) action:@selector(chooseOnlyFiles:) keyEquivalent:@""],
        [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Folders…", nil) action:@selector(chooseOnlyFolders:) keyEquivalent:@""],
        [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Message…", nil) action:@selector(composeMessage:) keyEquivalent:@""],
        [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Add from Clipboard", nil) action:@selector(addFromClipboard:) keyEquivalent:@""]
    ]) {
        item.target = self;
        [self.addSelectionPopup.menu addItem:item];
    }
    [self.addSelectionPopup.widthAnchor constraintEqualToConstant:78].active = YES;
    NSStackView *selectionActionsRow = LSControls(@[self.selectedContents, self.removeSelectionButton, self.clearSelectionButton, self.addSelectionPopup]);
    NSStackView *sources = LSControls(@[
        LSButton(NSLocalizedString(@"Files…", nil), self, @selector(chooseOnlyFiles:)),
        LSButton(NSLocalizedString(@"Folders…", nil), self, @selector(chooseOnlyFolders:)),
        LSButton(NSLocalizedString(@"Message…", nil), self, @selector(composeMessage:)),
        LSButton(NSLocalizedString(@"Add from Clipboard", nil), self, @selector(addFromClipboard:))
    ]);
    self.selectionSources = sources;
    NSStackView *selectionArea = [NSStackView stackViewWithViews:@[sources, selection]];
    selectionArea.orientation = NSUserInterfaceLayoutOrientationVertical;
    selectionArea.alignment = NSLayoutAttributeLeading;
    NSTextField *recipients = LSSectionHeading(NSLocalizedString(@"Nearby Devices", nil));
    [sendMode setAccessibilityLabel:NSLocalizedString(@"Send mode", nil)];
    self.deviceTableView.accessibilityLabel = recipients.stringValue;
    [sendMode.widthAnchor constraintEqualToConstant:183].active = YES;
    NSStackView *commands = LSControls(@[
        LSButton(NSLocalizedString(@"Refresh", nil), self, @selector(refreshDevices:)),
        LSButton(NSLocalizedString(@"Connect…", nil), self, @selector(connectByAddress:)),
        LSButton(NSLocalizedString(@"Favorites", nil), self, @selector(showFavoritesSection:)),
        sendMode
    ]);
    NSBox *divider = [[NSBox alloc] initWithFrame:NSZeroRect];
    divider.boxType = NSBoxSeparator;
    NSButton *help = LSButton(NSLocalizedString(@"Troubleshooting", nil), self, @selector(showTroubleshooting:));
    self.emptyDevicesLabel = LSLabel(NSLocalizedString(@"No nearby devices", nil), nil, [NSColor secondaryLabelColor]);
    NSDictionary *views = NSDictionaryOfVariableBindings(contentsHeading, selectionActionsRow, selectionArea, divider, recipients, commands, devices, help);
    for (NSView *view in views.allValues) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [page addSubview:view];
    }
    for (NSString *layout in @[@"H:|[contentsHeading]-(>=12)-[selectionActionsRow]|", @"H:|[selectionArea]|",
                              @"H:|[divider]|", @"H:|[recipients]-(>=10)-[commands]|", @"H:|[devices]|", @"H:|[help]",
                              @"V:|[selectionActionsRow]-6-[selectionArea]-18-[divider]-18-[commands]-8-[devices]-12-[help]|"]) {
        [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:layout options:0 metrics:nil views:views]];
    }
    self.selectionHeight = [selection.heightAnchor constraintEqualToConstant:28];
    [NSLayoutConstraint activateConstraints:@[
        self.selectionHeight,
        [selection.widthAnchor constraintEqualToAnchor:selectionArea.widthAnchor],
        [selectionActionsRow.heightAnchor constraintEqualToConstant:24],
        [contentsHeading.centerYAnchor constraintEqualToAnchor:selectionActionsRow.centerYAnchor],
        [recipients.centerYAnchor constraintEqualToAnchor:commands.centerYAnchor],
        [devices.heightAnchor constraintGreaterThanOrEqualToConstant:75]
    ]];
    self.emptyDevicesLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [page addSubview:self.emptyDevicesLabel];
    [self.emptyDevicesLabel.centerXAnchor constraintEqualToAnchor:devices.centerXAnchor].active = YES;
    [self.emptyDevicesLabel.centerYAnchor constraintEqualToAnchor:devices.centerYAnchor].active = YES;
    self.emptyDevicesLabel.hidden = self.devices.count != 0;
    [self.deviceTableView reloadData];
    [self placePage:page];
    [self updateFileSelection];
}

- (void)chooseOnlyFiles:(id)sender { [self chooseItemsWithDirectories:NO]; }
- (void)chooseOnlyFolders:(id)sender { [self chooseItemsWithDirectories:YES]; }

- (void)chooseItemsWithDirectories:(BOOL)directories {
    [self showSectionNamed:@"Send"];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = !directories;
    panel.canChooseDirectories = directories;
    panel.allowsMultipleSelection = YES;
    panel.resolvesAliases = YES;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSInteger result) {
        if (result == NSModalResponseOK && panel.URLs.count) [self addFilesToSelection:panel.URLs];
    }];
}

- (void)selectSendMode:(NSPopUpButton *)popup {
    NSInteger mode = popup.indexOfSelectedItem;
    if (mode == 2) {
        self.settingsStore.sendMode = NO;
        self.deviceTableView.allowsMultipleSelection = NO;
        [popup selectItemAtIndex:0];
        if (self.deviceTableView.selectedRow >= 0) [self.deviceTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)self.deviceTableView.selectedRow] byExtendingSelection:NO];
        if (!self.pendingFileURLs.count) {
            self.shareFilesAfterSelection = YES;
            [self chooseFiles:popup];
            return;
        }
        [self.httpServer setSharedFiles:self.pendingFileURLs];
        self.settingsStore.webMode = @"download";
        [self restartNetworkServices];
        [self showWebLink];
        return;
    }
    self.settingsStore.sendMode = mode == 1;
    self.deviceTableView.allowsMultipleSelection = self.settingsStore.sendMode;
    if (!self.settingsStore.sendMode && self.deviceTableView.selectedRow >= 0) {
        [self.deviceTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)self.deviceTableView.selectedRow] byExtendingSelection:NO];
    }
}

- (void)addFilesToSelection:(NSArray<NSURL *> *)files {
    NSMutableOrderedSet *selection = [NSMutableOrderedSet orderedSetWithArray:self.pendingFileURLs];
    for (NSURL *url in files) if (url.isFileURL) [selection addObject:url.URLByStandardizingPath];
    self.pendingFileURLs = selection.array;
    self.pendingMessage = nil;
    if (![self.currentSection isEqualToString:@"Send"]) [self showSectionNamed:@"Send"];
    else [self updateFileSelection];
    if (self.shareFilesAfterSelection && self.pendingFileURLs.count) {
        self.shareFilesAfterSelection = NO;
        [self.httpServer setSharedFiles:self.pendingFileURLs];
        self.settingsStore.webMode = @"download";
        [self restartNetworkServices];
        [self showWebLink];
    }
}

- (void)updateFileSelection {
    NSUInteger count = self.pendingMessage.length ? 1 : self.pendingFileURLs.count;
    self.selectionHeight.constant = MAX(1, MIN(3, count)) * 26 + 2;
    self.selectionSources.hidden = count > 0;
    self.selectionScroll.hidden = !count;
    self.clearSelectionButton.hidden = !count;
    self.removeSelectionButton.hidden = !count;
    self.addSelectionPopup.hidden = !count;
    self.selectedContents.hidden = !count;
    self.selectedContents.stringValue = self.pendingMessage.length ? NSLocalizedString(@"Message ready to send", nil) : count
        ? [NSString stringWithFormat:NSLocalizedString(@"%lu selected", nil), (unsigned long)self.pendingFileURLs.count]
        : @"";
    [self.selectionTableView reloadData];
    [self updateSendButton];
}

- (void)clearSendSelection:(id)sender {
    self.shareFilesAfterSelection = NO;
    self.pendingFileURLs = @[];
    self.pendingMessage = nil;
    [self updateFileSelection];
}

- (void)addFromClipboard:(id)sender {
    NSPasteboard *clipboard = [NSPasteboard generalPasteboard];
    NSArray *files = [clipboard readObjectsForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (files.count) {
        [self addFilesToSelection:files];
        return;
    }
    NSString *message = [clipboard stringForType:NSPasteboardTypeString];
    if (message.length) {
        self.pendingMessage = message;
        self.pendingFileURLs = @[];
        [self showSectionNamed:@"Send"];
        [self updateFileSelection];
        return;
    }
    NSImage *image = [[NSImage alloc] initWithPasteboard:clipboard];
    NSData *tiff = image.TIFFRepresentation;
    if (!tiff.length) { NSBeep(); return; }
    NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:tiff];
    NSData *png = [bitmap representationUsingType:NSPNGFileType properties:@{}];
    NSFileManager *manager = [NSFileManager defaultManager];
    NSURL *directory = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:[[NSUUID UUID] UUIDString] isDirectory:YES];
    NSURL *file = [directory URLByAppendingPathComponent:@"Clipboard.png"];
    NSError *error = nil;
    if ([manager createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0700} error:&error] &&
        [png writeToURL:file options:NSDataWritingAtomic error:&error]) {
        [self addFilesToSelection:@[file]];
    } else if (error) {
        [[NSAlert alertWithError:error] beginSheetModalForWindow:self.window completionHandler:nil];
    }
}

- (void)showDeviceDetails:(id)sender {
    NSInteger row = self.deviceTableView.clickedRow;
    LSDevice *device = row >= 0 && row < (NSInteger)self.devices.count ? self.devices[(NSUInteger)row] : [self selectedDevice];
    if (!device) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = device.alias;
    NSMutableArray *details = [NSMutableArray array];
    if (device.deviceModel.length) [details addObject:[NSString stringWithFormat:@"%@  %@", NSLocalizedString(@"Device model", nil), device.deviceModel]];
    [details addObject:[NSString stringWithFormat:@"%@  %@ %@", NSLocalizedString(@"Device type", nil), device.deviceType, device.version.length ? [NSString stringWithFormat:@"· %@", device.version] : @""]];
    NSArray<NSDictionary *> *deviceLogs = [self.discoveryService deviceLogEntriesForFingerprint:device.fingerprint];
    [details addObject:NSLocalizedString(@"Connection paths", nil)];
    if (!device.channels.count) [details addObject:device.protocol.uppercaseString];
    for (LSDeviceChannel *channel in device.channels) {
        NSString *inbound = channel.inboundDate ? [NSDateFormatter localizedStringFromDate:channel.inboundDate dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle] :
            NSLocalizedString(@"Not observed yet", nil);
        NSString *preferred = channel == device.channels.firstObject ? [NSString stringWithFormat:@" (%@)", NSLocalizedString(@"Preferred", nil)] : @"";
        [details addObject:[NSString stringWithFormat:@"%@  %@%@\n  %@: %@\n  %@: %@",
            channel.protocol.uppercaseString, LSFormattedEndpoint(channel.host, channel.port), preferred,
            NSLocalizedString(@"Outgoing from this Mac", nil), LSChannelState(channel), NSLocalizedString(@"Incoming to this Mac", nil), inbound]];
    }
    [details addObject:[NSString stringWithFormat:@"%@  %@", NSLocalizedString(@"Fingerprint", nil), device.fingerprint]];
    [details addObject:[NSString stringWithFormat:@"%@  %@", NSLocalizedString(@"Last Seen", nil), [NSDateFormatter localizedStringFromDate:device.lastSeen dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle]]];
    if (device.supportsDownload) [details addObject:NSLocalizedString(@"Browser download sharing is available.", nil)];
    [details addObject:NSLocalizedString(@"Device logs", nil)];
    NSUInteger visibleLogCount = MIN((NSUInteger)8, deviceLogs.count);
    for (NSUInteger index = 0; index < visibleLogCount; index++) {
        NSDictionary *entry = deviceLogs[index];
        NSDate *date = [entry[@"date"] isKindOfClass:[NSDate class]] ? entry[@"date"] : [NSDate date];
        [details addObject:[NSString stringWithFormat:@"[%@] %@", [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle], entry[@"event"] ?: @""]];
    }
    if (deviceLogs.count > visibleLogCount) {
        [details addObject:[NSString stringWithFormat:NSLocalizedString(@"Showing the latest %lu device events", nil), (unsigned long)visibleLogCount]];
    }
    NSScrollView *detailsScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 475, 220)];
    detailsScroll.borderType = NSBezelBorder;
    detailsScroll.hasVerticalScroller = YES;
    NSTextView *detailsText = [[NSTextView alloc] initWithFrame:detailsScroll.contentView.bounds];
    detailsText.autoresizingMask = NSViewWidthSizable;
    detailsText.textContainer.widthTracksTextView = YES;
    detailsText.editable = NO;
    detailsText.string = [details componentsJoinedByString:@"\n"];
    detailsScroll.documentView = detailsText;
    alert.accessoryView = detailsScroll;
    BOOL isFavorite = [self.settingsStore.favorites indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger index, BOOL *stop) {
        return [entry[@"fingerprint"] caseInsensitiveCompare:device.fingerprint] == NSOrderedSame;
    }] != NSNotFound;
    NSInteger nextResponse = NSAlertFirstButtonReturn;
    [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
    nextResponse++;
    [alert addButtonWithTitle:NSLocalizedString(isFavorite ? @"Remove Favorite" : @"Add to Favorites", nil)];
    NSInteger favoriteResponse = nextResponse++;
    NSInteger verifyResponse = -1;
    NSInteger testResponse = -1;
    if ([device.protocol isEqualToString:@"https"]) {
        verifyResponse = nextResponse++;
        [alert addButtonWithTitle:NSLocalizedString(@"Verify Fingerprint…", nil)];
    }
    if (![device.protocol isEqualToString:@"webrtc"]) {
        testResponse = nextResponse++;
        [alert addButtonWithTitle:NSLocalizedString(@"Test Connection", nil)];
    }
    NSInteger copyFingerprintResponse = nextResponse++;
    [alert addButtonWithTitle:NSLocalizedString(@"Copy Fingerprint", nil)];
    NSInteger copyLogResponse = nextResponse++;
    NSButton *copyLogButton = [alert addButtonWithTitle:NSLocalizedString(@"Copy Device Log", nil)];
    copyLogButton.enabled = deviceLogs.count > 0;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == favoriteResponse) {
            if (isFavorite) [self removeFavoriteWithFingerprint:device.fingerprint];
            else if (![device.fingerprint hasPrefix:@"webrtc-session:"]) [self storeFavorite:device];
        } else if (response == verifyResponse) {
            [self verifyDeviceFingerprint:device];
        } else if (response == testResponse) {
            [self verifyDeviceConnection:device];
        } else if (response == copyFingerprintResponse) {
            NSPasteboard *board = [NSPasteboard generalPasteboard];
            [board clearContents];
            [board setString:device.fingerprint forType:NSPasteboardTypeString];
        } else if (response == copyLogResponse) {
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (NSDictionary *entry in deviceLogs) {
                NSDate *date = [entry[@"date"] isKindOfClass:[NSDate class]] ? entry[@"date"] : [NSDate date];
                [lines addObject:[NSString stringWithFormat:@"[%@] %@ %@", [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle], entry[@"host"] ?: device.host, entry[@"event"] ?: @""]];
            }
            NSPasteboard *board = [NSPasteboard generalPasteboard];
            [board clearContents];
            [board setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
        }
    }];
}

- (void)removeFavoriteWithFingerprint:(NSString *)fingerprint {
    NSMutableArray *favorites = [self.settingsStore.favorites mutableCopy];
    NSUInteger index = [favorites indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger idx, BOOL *stop) {
        return [entry[@"fingerprint"] caseInsensitiveCompare:fingerprint] == NSOrderedSame;
    }];
    if (index == NSNotFound) return;
    [favorites removeObjectAtIndex:index];
    self.settingsStore.favorites = favorites;
    [self.webRTC updateTrustedDevices];
    if ([self.currentSection isEqualToString:@"Favorites"]) [self buildFavoritesPage];
}

- (void)verifyDeviceFingerprint:(LSDevice *)device {
    NSString *local = [[self.identityManager.fingerprint stringByReplacingOccurrencesOfString:@":" withString:@""] uppercaseString];
    NSString *remote = [[device.fingerprint stringByReplacingOccurrencesOfString:@":" withString:@""] uppercaseString];
    NSArray *sorted = [@[local, remote] sortedArrayUsingSelector:@selector(compare:)];
    NSString *combined = [sorted componentsJoinedByString:@""];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(combined.UTF8String, (CC_LONG)strlen(combined.UTF8String), digest);
    NSMutableString *shortFingerprint = [NSMutableString stringWithCapacity:32];
    for (NSUInteger index = 0; index < 16; index++) [shortFingerprint appendFormat:@"%02X", digest[index]];
    NSMutableArray *groups = [NSMutableArray array];
    for (NSUInteger index = 0; index < 4; index++) [groups addObject:[shortFingerprint substringWithRange:NSMakeRange(index * 8, 8)]];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Verify Device Fingerprint", nil);
    alert.informativeText = NSLocalizedString(@"Compare this code on both devices over a trusted channel. Matching codes confirm that both devices see the same pair of TLS certificates.", nil);
    NSTextView *text = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 360, 92)];
    text.string = [NSString stringWithFormat:@"%@\n%@\n%@\n%@", groups[0], groups[1], groups[2], groups[3]];
    text.font = [NSFont userFixedPitchFontOfSize:20];
    text.alignment = NSCenterTextAlignment;
    text.editable = NO;
    text.selectable = YES;
    alert.accessoryView = text;
    [alert addButtonWithTitle:NSLocalizedString(@"Copy Verification Code", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        [pasteboard setString:shortFingerprint forType:NSPasteboardTypeString];
    }];
}

- (void)verifyDeviceConnection:(LSDevice *)device {
    [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Testing connection to %@", nil), device.alias]];
    LSHTTPClient *probe = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager deviceName:self.settingsStore.deviceName settingsStore:self.settingsStore];
    probe.discoveryService = self.discoveryService;
    [probe registerAnnouncedDevice:device completion:^(LSDevice *confirmed, NSError *error) {
        if (error) [self.discoveryService recordOutboundConnectionToDevice:device error:error];
        NSAlert *result = [[NSAlert alloc] init];
        result.messageText = confirmed ? [NSString stringWithFormat:NSLocalizedString(@"%@ is reachable", nil), confirmed.alias] : NSLocalizedString(@"Connection test failed", nil);
        result.informativeText = error.localizedDescription ?: [NSString stringWithFormat:@"%@ %@:%lu", confirmed.protocol.uppercaseString, confirmed.host, (unsigned long)confirmed.port];
        [result addButtonWithTitle:NSLocalizedString(@"OK", nil)];
        [result beginSheetModalForWindow:self.window completionHandler:nil];
        if (confirmed) {
            [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Connection verified · %@ · %@", nil), confirmed.alias, confirmed.host]];
        } else {
            [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Connection test failed · %@ · %@", nil), device.alias, error.localizedDescription ?: @""]];
        }
    }];
}

- (void)removeSelectedFiles:(id)sender {
    if (self.pendingMessage.length) {
        self.pendingMessage = nil;
        [self updateFileSelection];
        return;
    }
    NSMutableIndexSet *selection = [self.selectionTableView.selectedRowIndexes mutableCopy];
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        NSInteger clicked = self.selectionTableView.clickedRow;
        if (clicked >= 0 && clicked < (NSInteger)self.pendingFileURLs.count && ![selection containsIndex:(NSUInteger)clicked])
            selection = [NSMutableIndexSet indexSetWithIndex:(NSUInteger)clicked];
    }
    NSMutableArray *files = [self.pendingFileURLs mutableCopy];
    [files removeObjectsAtIndexes:selection];
    self.pendingFileURLs = files;
    [self updateFileSelection];
}
- (void)buildReceivePage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView *actions = LSControls(@[
        LSButton(NSLocalizedString(@"History", nil), self, @selector(showHistorySection:)),
        LSButton(NSLocalizedString(@"Device Details…", nil), self, @selector(showLocalDeviceDetails:))
    ]);
    NSImageView *logo = [[NSImageView alloc] initWithFrame:NSZeroRect];
    NSString *path = [[NSBundle mainBundle] pathForResource:@"LocalSendEC-1024" ofType:@"png"];
    if (path) logo.image = [[NSImage alloc] initWithContentsOfFile:path];
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    logo.accessibilityElement = NO;
    [logo.widthAnchor constraintEqualToConstant:120].active = YES;
    [logo.heightAnchor constraintEqualToConstant:120].active = YES;
    self.receiverNameLabel = LSLabel(self.settingsStore.deviceName, [NSFont systemFontOfSize:34], self.titleLabel.textColor);
    self.receiverNameLabel.alignment = NSCenterTextAlignment;
    self.receiverNameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.receiverNameLabel.toolTip = self.settingsStore.deviceName;
    self.receiverCodeLabel = LSLabel(@"", [NSFont systemFontOfSize:20], [NSColor secondaryLabelColor]);
    self.receiverCodeLabel.alignment = NSCenterTextAlignment;
    self.receiverCodeLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.receiverStateLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
    NSStackView *identity = [NSStackView stackViewWithViews:@[logo, self.receiverNameLabel, self.receiverCodeLabel, self.receiverStateLabel]];
    identity.orientation = NSUserInterfaceLayoutOrientationVertical;
    identity.alignment = NSLayoutAttributeCenterX;
    identity.spacing = 8;
    [identity setCustomSpacing:14 afterView:logo];

    NSButton *browser = LSButton(NSLocalizedString(@"Receive via Link…", nil), self, @selector(enableWebReceive:));
    for (NSView *view in @[actions, identity, browser]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [page addSubview:view];
    }
    [NSLayoutConstraint activateConstraints:@[
        [actions.topAnchor constraintEqualToAnchor:page.topAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
        [identity.centerXAnchor constraintEqualToAnchor:page.centerXAnchor],
        [identity.centerYAnchor constraintEqualToAnchor:page.centerYAnchor],
        [identity.widthAnchor constraintLessThanOrEqualToAnchor:page.widthAnchor constant:-32],
        [identity.topAnchor constraintGreaterThanOrEqualToAnchor:actions.bottomAnchor constant:12],
        [browser.centerXAnchor constraintEqualToAnchor:page.centerXAnchor],
        [browser.bottomAnchor constraintEqualToAnchor:page.bottomAnchor constant:-8],
        [browser.topAnchor constraintGreaterThanOrEqualToAnchor:identity.bottomAnchor constant:16]
    ]];
    [self placePage:page];
    [self updateReceiverControls];
}

- (void)showLocalDeviceDetails:(id)sender {
    if (self.receiveDetailsPopover.isShown) {
        [self.receiveDetailsPopover close];
        return;
    }
    NSMutableArray *addresses = [NSMutableArray array];
    for (NSDictionary *interface in [self.settingsStore activeNetworkInterfaces]) {
        if (![self.settingsStore allowsInterfaceNamed:interface[@"name"] addresses:interface[@"addresses"]]) continue;
        for (NSString *host in interface[@"addresses"])
            [addresses addObject:LSFormattedEndpoint(host, self.settingsStore.port)];
    }
    NSStackView *stack = [self verticalStack];
    stack.edgeInsets = NSEdgeInsetsMake(14, 16, 16, 16);
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"This Mac", nil))];
    [stack addArrangedSubview:LSWrappingLabel(self.settingsStore.deviceName, 280, nil)];
    NSString *transport = self.settingsStore.usesHTTPS ? NSLocalizedString(@"Encrypted HTTPS", nil) : NSLocalizedString(@"Unencrypted HTTP", nil);
    [stack addArrangedSubview:LSLabel(transport, nil, [NSColor secondaryLabelColor])];
    NSString *endpoints = addresses.count ? [addresses componentsJoinedByString:@"\n"] : NSLocalizedString(@"No active network address", nil);
    NSTextField *address = LSWrappingLabel(endpoints, 280, nil);
    address.selectable = YES;
    [stack addArrangedSubview:address];
    NSButton *qr = LSButton(NSLocalizedString(@"Show QR Code…", nil), self, @selector(showMyQRCode:));
    self.receivePageToggle = LSButton(@"", self, @selector(toggleReceiver:));
    [stack addArrangedSubview:LSControls(@[qr, self.receivePageToggle])];
    [self updateReceiverControls];
    NSSize size = stack.fittingSize;
    NSViewController *controller = [[NSViewController alloc] init];
    controller.view = LSScrollForStack(stack, NO);
    self.receiveDetailsPopover = [[NSPopover alloc] init];
    self.receiveDetailsPopover.appearance = self.window.appearance;
    self.receiveDetailsPopover.behavior = NSPopoverBehaviorTransient;
    self.receiveDetailsPopover.contentViewController = controller;
    self.receiveDetailsPopover.contentSize = NSMakeSize(size.width + 16, MIN(size.height + 2, 330));
    NSView *anchor = sender;
    [self.receiveDetailsPopover showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSMinYEdge];
}

static NSProgressIndicator *LSTransferProgressIndicator(NSString *label) {
    NSProgressIndicator *progress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    progress.style = NSProgressIndicatorBarStyle;
    progress.indeterminate = NO;
    progress.maxValue = 1;
    progress.accessibilityLabel = label;
    [progress.heightAnchor constraintEqualToConstant:16].active = YES;
    return progress;
}

static NSString *LSFileSize(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)MIN(bytes, LLONG_MAX) countStyle:NSByteCountFormatterCountStyleFile];
}

- (NSArray<LSTransfer *> *)availableTransfers {
    NSMutableArray *transfers = [self.outgoingTransfers mutableCopy];
    for (LSTransfer *transfer in self.incomingTransfers.allValues)
        if (![transfers containsObject:transfer]) [transfers addObject:transfer];
    if (self.displayedTransfer && ![transfers containsObject:self.displayedTransfer]) [transfers addObject:self.displayedTransfer];
    return transfers;
}

- (void)buildTransfersPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    self.transferPicker = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.transferPicker.target = self;
    self.transferPicker.action = @selector(selectDisplayedTransfer:);
    self.transferPicker.accessibilityLabel = NSLocalizedString(@"Transfers", nil);
    self.transferPicker.lineBreakMode = NSLineBreakByTruncatingTail;
    self.transferStatusLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
    self.transferStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.transferProgressLabel = LSSectionHeading(@"");
    self.transferDetailsLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
    self.transferDetailsLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.totalTransferProgress = LSTransferProgressIndicator(NSLocalizedString(@"Total Progress", nil));

    self.transferFilesStack = [self verticalControlStack];
    self.transferFilesStack.spacing = 14;
    self.transferFilesStack.edgeInsets = NSEdgeInsetsMake(4, 0, 12, 0);
    self.transferFilesScroll = LSScrollForStack(self.transferFilesStack, NO);
    NSView *document = self.transferFilesScroll.documentView;
    [self.transferFilesStack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor constant:-4].active = YES;
    self.transferFileRows = [NSMutableDictionary dictionary];
    self.displayedFiles = nil;

    NSButton *details = LSCheckbox(NSLocalizedString(@"Show Details", nil), self, @selector(toggleTransferDetails:), self.showTransferDetails);
    self.transferActionButton = LSButton(NSLocalizedString(@"Cancel", nil), self, @selector(handleTransferAction:));
    NSStackView *actions = LSControls(@[details, self.transferActionButton]);
    NSBox *separator = [[NSBox alloc] initWithFrame:NSZeroRect];
    separator.boxType = NSBoxSeparator;
    NSStackView *footer = [NSStackView stackViewWithViews:@[
        separator, self.transferProgressLabel, self.totalTransferProgress, self.transferDetailsLabel, actions
    ]];
    footer.orientation = NSUserInterfaceLayoutOrientationVertical;
    footer.alignment = NSLayoutAttributeTrailing;
    footer.spacing = 8;
    for (NSView *view in @[self.transferPicker, self.transferStatusLabel, self.transferFilesScroll, footer]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [page addSubview:view];
    }
    [NSLayoutConstraint activateConstraints:@[
        [self.transferPicker.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
        [self.transferPicker.topAnchor constraintEqualToAnchor:page.topAnchor],
        [self.transferPicker.widthAnchor constraintLessThanOrEqualToConstant:220],
        [self.transferStatusLabel.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
        [self.transferStatusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.transferPicker.leadingAnchor constant:-12],
        [self.transferStatusLabel.centerYAnchor constraintEqualToAnchor:self.transferPicker.centerYAnchor],
        [self.transferFilesScroll.topAnchor constraintEqualToAnchor:self.transferPicker.bottomAnchor constant:12],
        [self.transferFilesScroll.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
        [self.transferFilesScroll.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
        [self.transferFilesScroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-12],
        [footer.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
        [footer.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
        [footer.bottomAnchor constraintEqualToAnchor:page.bottomAnchor],
        [separator.widthAnchor constraintEqualToAnchor:footer.widthAnchor],
        [self.transferProgressLabel.widthAnchor constraintEqualToAnchor:footer.widthAnchor],
        [self.totalTransferProgress.widthAnchor constraintEqualToAnchor:footer.widthAnchor],
        [self.transferDetailsLabel.widthAnchor constraintEqualToAnchor:footer.widthAnchor]
    ]];
    [self placePage:page];
    [self reloadTransferPicker];
    [self updateTransferDisplay];
    self.transferDisplayTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(transferDisplayTick:) userInfo:nil repeats:YES];
}

- (void)reloadTransferPicker {
    NSArray<LSTransfer *> *transfers = [self availableTransfers];
    [self.transferPicker removeAllItems];
    for (LSTransfer *transfer in transfers) {
        NSString *title = transfer.destination ? NSLocalizedString(@"From %@", nil) : NSLocalizedString(@"To %@", nil);
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:title, transfer.peer] action:NULL keyEquivalent:@""];
        item.representedObject = transfer;
        [self.transferPicker.menu addItem:item];
        if (transfer == self.displayedTransfer) [self.transferPicker selectItem:item];
    }
    self.transferPicker.hidden = transfers.count <= 1;
    self.transferPicker.enabled = transfers.count > 1;
}

- (void)selectDisplayedTransfer:(NSPopUpButton *)picker {
    LSTransfer *transfer = picker.selectedItem.representedObject;
    if (transfer) [self showTransfer:transfer];
}

- (void)showTransfer:(LSTransfer *)transfer {
    if (self.displayedTransfer != transfer) {
        [self.autoFinishTimer invalidate];
        self.autoFinishTimer = nil;
    }
    self.displayedTransfer = transfer;
    [self showSectionNamed:@"Transfers"];
    [self reloadTransferPicker];
    [self updateTransferDisplay];
}

- (void)addTransferRows:(LSTransfer *)transfer {
    for (NSView *view in [self.transferFilesStack.arrangedSubviews copy]) {
        [self.transferFilesStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    [self.transferFileRows removeAllObjects];
    self.displayedFiles = transfer.files;
    for (NSDictionary *file in transfer.files) {
        NSString *name = transfer.message ? NSLocalizedString(@"Message", nil) : file[@"fileName"];
        NSString *title = [NSString stringWithFormat:@"%@ (%@)", name, LSFileSize([file[@"size"] unsignedLongLongValue])];
        LSTransferFileRow *row = [[LSTransferFileRow alloc] initWithFrame:NSZeroRect];
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        NSString *extension = [name pathExtension];
        icon.image = [[NSWorkspace sharedWorkspace] iconForFileType:extension.length ? extension : @"public.data"];
        icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        icon.accessibilityElement = NO;
        NSTextField *label = LSLabel(title, nil, nil);
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        label.toolTip = title;
        row.progress = LSTransferProgressIndicator(name);
        for (NSView *view in @[icon, label, row.progress]) {
            view.translatesAutoresizingMaskIntoConstraints = NO;
            [row addSubview:view];
        }
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:32],
            [icon.heightAnchor constraintEqualToConstant:32],
            [label.topAnchor constraintEqualToAnchor:row.topAnchor],
            [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:10],
            [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [row.progress.leadingAnchor constraintEqualToAnchor:label.leadingAnchor],
            [row.progress.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [row.progress.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:4],
            [row.progress.bottomAnchor constraintEqualToAnchor:row.bottomAnchor]
        ]];
        [self.transferFilesStack addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:self.transferFilesStack.widthAnchor].active = YES;
        self.transferFileRows[file[@"id"]] = row;
    }
}

- (void)toggleTransferDetails:(NSButton *)button {
    self.showTransferDetails = button.state == NSOnState;
    [self updateTransferDisplay];
}

- (void)transferDisplayTick:(NSTimer *)timer { [self updateTransferDisplay]; }

- (void)updateTransferDisplay {
    if (![self.currentSection isEqualToString:@"Transfers"] || !self.totalTransferProgress) return;
    LSTransfer *transfer = self.displayedTransfer;
    BOOL completed = transfer.finished && !transfer.failed;
    if (transfer) {
        self.titleLabel.stringValue = transfer.destination ? NSLocalizedString(@"Receiving Files", nil) :
            (transfer.message ? NSLocalizedString(@"Sending Message", nil) : NSLocalizedString(@"Sending Files", nil));
    } else self.titleLabel.stringValue = NSLocalizedString(@"Transfers", nil);

    if (self.displayedFiles != transfer.files) [self addTransferRows:transfer];
    for (NSDictionary *file in transfer.files) {
        NSString *fileID = file[@"id"];
        unsigned long long size = [file[@"size"] unsignedLongLongValue];
        double fraction = [transfer.completedIDs containsObject:fileID] ? 1 :
            (size ? MIN(1, [transfer.fileBytes[fileID] doubleValue] / size) : 0);
        self.transferFileRows[fileID].progress.doubleValue = fraction;
    }
    NSString *peer = transfer.destination ? [NSString stringWithFormat:NSLocalizedString(@"From %@", nil), transfer.peer] :
        [NSString stringWithFormat:NSLocalizedString(@"To %@", nil), transfer.peer ?: @""];
    if (transfer.destination.length) {
        NSString *folder = [transfer.destination stringByAbbreviatingWithTildeInPath];
        peer = [NSString stringWithFormat:NSLocalizedString(@"%@ · Save to %@", nil), peer, folder];
    }
    if (!completed && transfer.status.length) peer = [NSString stringWithFormat:@"%@ · %@", peer, transfer.status];
    self.transferStatusLabel.stringValue = transfer ? peer : NSLocalizedString(@"No transfers", nil);
    self.transferStatusLabel.toolTip = self.transferStatusLabel.stringValue;
    NSTimeInterval elapsed = transfer.startDate ? [(transfer.endDate ?: [NSDate date]) timeIntervalSinceDate:transfer.startDate] : 0;
    NSUInteger seconds = (NSUInteger)MAX(0, elapsed);
    if (completed) {
        self.transferProgressLabel.stringValue = NSLocalizedString(@"Completed", nil);
    } else {
        self.transferProgressLabel.stringValue = transfer ? [NSString stringWithFormat:NSLocalizedString(@"Total Progress (%lu:%02lu)", nil),
            (unsigned long)(seconds / 60), (unsigned long)(seconds % 60)] : NSLocalizedString(@"Total Progress", nil);
    }
    self.totalTransferProgress.doubleValue = completed ? 1 : (transfer.totalBytes ?
        MIN(1, (double)transfer.bytes / transfer.totalBytes) : (transfer.totalFiles ? (double)transfer.completedFiles / transfer.totalFiles : 0));
    NSString *amount = [NSString stringWithFormat:NSLocalizedString(@"%lu of %lu files · %@ of %@", nil),
        (unsigned long)transfer.completedFiles, (unsigned long)transfer.totalFiles, LSFileSize(transfer.bytes), LSFileSize(transfer.totalBytes)];
    self.transferDetailsLabel.stringValue = elapsed > 0 && transfer.bytes ?
        [NSString stringWithFormat:NSLocalizedString(@"%@ · %@/s", nil), amount, LSFileSize((unsigned long long)(transfer.bytes / MAX(1, elapsed)))] : amount;
    self.transferDetailsLabel.hidden = !self.showTransferDetails || !transfer;
    self.transferActionButton.title = !transfer || transfer.finished ? NSLocalizedString(@"Done", nil) : NSLocalizedString(@"Cancel", nil);
    self.transferActionButton.enabled = !transfer.cancelling || transfer.finished;
}

- (void)handleTransferAction:(id)sender {
    LSTransfer *transfer = self.displayedTransfer;
    if (!transfer || transfer.finished) {
        [self returnToParentSection:sender];
        return;
    }
    if (transfer.cancelling) return;
    transfer.cancelling = YES;
    if (transfer.client) [transfer.client cancel];
    else if ([transfer.sessionID isEqualToString:self.webRTCReceiveID]) {
        [self.webRTC sendCommand:@{@"action": @"cancel", @"sessionId": transfer.sessionID}];
    } else {
        [self.httpServer cancelReceiveSession:transfer.sessionID];
    }
    [self updateTransferDisplay];
}

- (void)finishTransferDisplay:(NSTimer *)timer {
    self.autoFinishTimer = nil;
    if ([self.currentSection isEqualToString:@"Transfers"] && self.displayedTransfer == timer.userInfo)
        [self returnToParentSection:self];
}

- (void)scheduleTransferDismissal:(LSTransfer *)transfer {
    if (!transfer.finished || transfer.failed || !self.settingsStore.autoFinish || self.displayedTransfer != transfer ||
        ![self.currentSection isEqualToString:@"Transfers"]) return;
    [self.autoFinishTimer invalidate];
    self.autoFinishTimer = [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(finishTransferDisplay:)
        userInfo:transfer repeats:NO];
}


- (void)buildFavoritesPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    self.favoritesTableView = [self createTableWithColumns:@[
        @{@"id": @"name", @"title": NSLocalizedString(@"Device", nil), @"width": @230},
        @{@"id": @"address", @"title": NSLocalizedString(@"Connection", nil), @"width": @330},
        @{@"id": @"fingerprint", @"title": NSLocalizedString(@"Fingerprint", nil), @"width": @270}
    ]];
    [self.favoritesTableView tableColumnWithIdentifier:@"address"].minWidth = 220;
    self.favoritesTableView.doubleAction = @selector(useFavorite:);
    self.favoritesTableView.target = self;
    NSScrollView *scroll = [self tableScroll:self.favoritesTableView];
    NSView *bar = [[NSView alloc] initWithFrame:NSZeroRect];
    NSButton *add = LSButton(NSLocalizedString(@"Add Favorite…", nil), self, @selector(addFavoriteByAddress:));
    NSButton *remove = LSButton(NSLocalizedString(@"Remove", nil), self, @selector(removeFavorite:));
    NSButton *edit = LSButton(NSLocalizedString(@"Edit…", nil), self, @selector(editFavorite:));
    NSButton *copyAddress = LSButton(NSLocalizedString(@"Copy Address", nil), self, @selector(copySelectedFavoriteAddress:));
    self.selectedFavoriteAddressButton = copyAddress;
    copyAddress.enabled = self.favoritesTableView.selectedRow >= 0;
    add.translatesAutoresizingMaskIntoConstraints = NO;
    remove.translatesAutoresizingMaskIntoConstraints = NO;
    edit.translatesAutoresizingMaskIntoConstraints = NO;
    copyAddress.translatesAutoresizingMaskIntoConstraints = NO;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:add];
    [bar addSubview:remove];
    [bar addSubview:edit];
    [bar addSubview:copyAddress];
    [bar addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[add(120)]-8-[edit(90)]-8-[remove(90)]-8-[copyAddress(110)]" options:0 metrics:nil views:NSDictionaryOfVariableBindings(add, edit, remove, copyAddress)]];
    [bar addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[add]|" options:0 metrics:nil views:NSDictionaryOfVariableBindings(add)]];
    [bar addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[remove]|" options:0 metrics:nil views:NSDictionaryOfVariableBindings(remove)]];
    [bar addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[edit]|" options:0 metrics:nil views:NSDictionaryOfVariableBindings(edit)]];
    [bar addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[copyAddress]|" options:0 metrics:nil views:NSDictionaryOfVariableBindings(copyAddress)]];
    [page addSubview:scroll];
    [page addSubview:bar];
    NSDictionary *views = NSDictionaryOfVariableBindings(scroll, bar);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[scroll]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[bar]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[scroll]-10-[bar(32)]|" options:0 metrics:nil views:views]];
    [self.favoritesTableView reloadData];
    [self placePage:page];
}

- (void)useFavorite:(id)sender {
    NSInteger row = self.favoritesTableView.selectedRow;
    if (row < 0 || row >= (NSInteger)self.settingsStore.favorites.count || self.probing) return;
    NSDictionary *favorite = self.settingsStore.favorites[(NSUInteger)row];
    NSString *fingerprint = [favorite[@"fingerprint"] uppercaseString];
    for (LSDevice *device in self.devices) {
        if ([device.fingerprint.uppercaseString isEqualToString:fingerprint]) {
            [self selectConnectedDevice:device];
            return;
        }
    }

    NSMutableArray<LSDeviceChannel *> *channels = [NSMutableArray array];
    NSArray *records = [favorite[@"channels"] isKindOfClass:[NSArray class]] ? favorite[@"channels"] : @[];
    for (NSDictionary *record in records) {
        LSDeviceChannel *channel = [LSDeviceChannel channelWithDictionary:record];
        if (channel) [channels addObject:channel];
    }
    LSDevice *device = [[LSDevice alloc] initWithAnnouncement:favorite host:favorite[@"host"] ?: @""];
    if (!channels.count) [channels addObjectsFromArray:device.channels];
    self.probing = YES;
    self.statusLabel.stringValue = NSLocalizedString(@"Connecting to device…", nil);
    [self verifyFavorite:device channels:channels index:0 generation:self.networkRestartGeneration];
}

- (void)verifyFavorite:(LSDevice *)device channels:(NSArray<LSDeviceChannel *> *)channels index:(NSUInteger)index
            generation:(NSUInteger)generation {
    if (generation != self.networkRestartGeneration || ![self.currentSection isEqualToString:@"Favorites"]) {
        self.probing = NO;
        return;
    }
    if (index == channels.count) {
        self.probing = NO;
        self.statusLabel.stringValue = NSLocalizedString(@"The device did not respond.", nil);
        return;
    }
    LSHTTPClient *probe = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager
        deviceName:self.settingsStore.deviceName settingsStore:self.settingsStore];
    [probe registerAnnouncedDevice:[device deviceUsingChannel:channels[index]] completion:^(LSDevice *reachable, NSError *error) {
        if (generation != self.networkRestartGeneration) {
            self.probing = NO;
            return;
        }
        if (reachable) {
            self.probing = NO;
            [self.discoveryService recordOutboundConnectionToDevice:reachable error:nil];
            if ([self.currentSection isEqualToString:@"Favorites"]) [self selectConnectedDevice:reachable];
        } else {
            [self verifyFavorite:device channels:channels index:index + 1 generation:generation];
        }
    }];
}

- (void)buildHistoryPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    self.historyTableView = [self createTableWithColumns:@[
        @{@"id": @"file", @"title": NSLocalizedString(@"Item", nil), @"width": @280},
        @{@"id": @"sender", @"title": NSLocalizedString(@"Device", nil), @"width": @170},
        @{@"id": @"date", @"title": NSLocalizedString(@"Date", nil), @"width": @180}
    ]];
    self.historyTableView.doubleAction = @selector(openHistoryItem:);
    self.historyTableView.target = self;
    NSMenu *actions = [[NSMenu alloc] init];
    [actions addItemWithTitle:NSLocalizedString(@"Open", nil) action:@selector(openHistoryItem:) keyEquivalent:@""].target = self;
    [actions addItemWithTitle:NSLocalizedString(@"Show in Finder", nil) action:@selector(revealHistoryItem:) keyEquivalent:@""].target = self;
    [actions addItemWithTitle:NSLocalizedString(@"Remove", nil) action:@selector(removeHistoryEntry:) keyEquivalent:@""].target = self;
    self.historyTableView.menu = actions;
    NSScrollView *scroll = [self tableScroll:self.historyTableView];
    self.removeHistoryButton = LSButton(NSLocalizedString(@"Remove Selected", nil), self, @selector(removeHistoryEntry:));
    NSStackView *bar = LSControls(@[
        LSButton(NSLocalizedString(@"Open Receive Folder", nil), self, @selector(openReceiveFolder:)),
        self.removeHistoryButton,
        LSButton(NSLocalizedString(@"Clear History…", nil), self, @selector(clearHistory:))
    ]);
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    self.removeHistoryButton.enabled = self.historyTableView.selectedRow >= 0;
    [page addSubview:scroll];
    [page addSubview:bar];
    NSDictionary *views = NSDictionaryOfVariableBindings(scroll, bar);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[scroll]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[bar]" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[scroll]-10-[bar]|" options:0 metrics:nil views:views]];
    self.subtitleLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"%lu transfer items", nil), (unsigned long)self.settingsStore.history.count];
    [self.historyTableView reloadData];
    [self placePage:page];
}
- (void)buildDiagnosticsPage { NSView *page = [[NSView alloc] initWithFrame:NSZeroRect]; self.diagnosticTableView = [self createTableWithColumns:@[@{@"id": @"date", @"title": NSLocalizedString(@"Time", nil), @"width": @180}, @{@"id": @"message", @"title": NSLocalizedString(@"Event", nil), @"width": @560}]]; NSScrollView *scroll = [self tableScroll:self.diagnosticTableView]; NSButton *clear = LSButton(NSLocalizedString(@"Clear Log", nil), self, @selector(clearDiagnostics:)); scroll.translatesAutoresizingMaskIntoConstraints = NO; clear.translatesAutoresizingMaskIntoConstraints = NO; [page addSubview:scroll]; [page addSubview:clear]; NSDictionary *views = NSDictionaryOfVariableBindings(scroll, clear); [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[scroll]|" options:0 metrics:nil views:views]]; [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[clear]" options:0 metrics:nil views:views]]; [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[scroll]-10-[clear(32)]|" options:0 metrics:nil views:views]]; [self.diagnosticTableView reloadData]; [self placePage:page]; }

- (void)buildHTTPLogsPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    self.httpLogTableView = [self createTableWithColumns:@[
        @{@"id": @"date", @"title": NSLocalizedString(@"Time", nil), @"width": @105},
        @{@"id": @"host", @"title": NSLocalizedString(@"Host", nil), @"width": @150},
        @{@"id": @"request", @"title": NSLocalizedString(@"Request", nil), @"width": @350},
        @{@"id": @"status", @"title": NSLocalizedString(@"Status", nil), @"width": @70}
    ]];
    NSScrollView *scroll = [self tableScroll:self.httpLogTableView];
    NSButton *copy = LSButton(NSLocalizedString(@"Copy Logs", nil), self, @selector(copyHTTPLogs:));
    NSButton *clear = LSButton(NSLocalizedString(@"Clear Logs", nil), self, @selector(clearHTTPLogs:));
    for (NSView *view in @[scroll, copy, clear]) { view.translatesAutoresizingMaskIntoConstraints = NO; [page addSubview:view]; }
    NSDictionary *views = NSDictionaryOfVariableBindings(scroll, copy, clear);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[scroll]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[copy(110)]-8-[clear(110)]" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[scroll]-10-[copy(32)]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[clear(32)]|" options:0 metrics:nil views:views]];
    [self.httpLogTableView reloadData];
    [self placePage:page];
}

- (void)copyHTTPLogs:(id)sender {
    NSArray *entries = self.httpServer.httpLogEntries;
    NSMutableArray *lines = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        NSString *time = [NSDateFormatter localizedStringFromDate:entry[@"date"] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        [lines addObject:[NSString stringWithFormat:@"[%@] %@ %@ %@", time, entry[@"host"] ?: @"", entry[@"status"] ?: @0, entry[@"request"] ?: @""]];
    }
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
}

- (void)clearHTTPLogs:(id)sender {
    [self.httpServer clearHTTPLog];
    [self.httpLogTableView reloadData];
}

- (void)buildDiscoveryDebugPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView *stack = [self verticalStack];
    [stack addArrangedSubview:LSLabel([NSString stringWithFormat:NSLocalizedString(@"Multicast group %@ · Port %lu", nil), self.settingsStore.multicastGroup, (unsigned long)self.settingsStore.port], nil, [NSColor grayColor])];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Announce Now", nil), self, @selector(refreshDevices:))];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Network Interfaces…", nil), self, @selector(showNetworkInterfaces:))];
    [stack addArrangedSubview:LSLabel(NSLocalizedString(@"Active Interfaces", nil), [NSFont boldSystemFontOfSize:16], nil)];
    self.discoveryTableView = [self createTableWithColumns:@[
        @{@"id": @"name", @"title": NSLocalizedString(@"Interface", nil), @"width": @120},
        @{@"id": @"addresses", @"title": NSLocalizedString(@"Addresses", nil), @"width": @470}
    ]];
    NSScrollView *scroll = [self tableScroll:self.discoveryTableView];
    scroll.hasVerticalScroller = YES;
    [scroll.heightAnchor constraintEqualToConstant:88].active = YES;
    [self.discoveryTableView reloadData];
    [stack addArrangedSubview:scroll];
    [stack addArrangedSubview:LSLabel(NSLocalizedString(@"Announcement Log", nil), [NSFont boldSystemFontOfSize:16], nil)];
    self.discoveryLogTableView = [self createTableWithColumns:@[
        @{@"id": @"date", @"title": NSLocalizedString(@"Time", nil), @"width": @105},
        @{@"id": @"event", @"title": NSLocalizedString(@"Event", nil), @"width": @335},
        @{@"id": @"host", @"title": NSLocalizedString(@"Host", nil), @"width": @145}
    ]];
    NSScrollView *logScroll = [self tableScroll:self.discoveryLogTableView];
    logScroll.hasVerticalScroller = YES;
    [logScroll.heightAnchor constraintGreaterThanOrEqualToConstant:100].active = YES;
    [stack addArrangedSubview:logScroll];
    NSStackView *actions = [NSStackView stackViewWithViews:@[
        LSButton(NSLocalizedString(@"Copy Log", nil), self, @selector(copyDiscoveryLog:)),
        LSButton(NSLocalizedString(@"Clear Log", nil), self, @selector(clearDiscoveryLog:))
    ]];
    actions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    actions.alignment = NSLayoutAttributeLeading;
    actions.spacing = 8;
    [stack addArrangedSubview:actions];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [page addSubview:stack];
    NSDictionary *views = NSDictionaryOfVariableBindings(stack);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[stack]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[stack]|" options:0 metrics:nil views:views]];
    [self.discoveryLogTableView reloadData];
    [self placePage:page];
}

- (void)copyDiscoveryLog:(id)sender {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *entry in self.discoveryService.discoveryLogEntries) {
        NSString *time = [NSDateFormatter localizedStringFromDate:entry[@"date"] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        [lines addObject:[NSString stringWithFormat:@"[%@] %@ %@", time, entry[@"host"] ?: @"", entry[@"event"] ?: @""]];
    }
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
}

- (void)clearDiscoveryLog:(id)sender {
    [self.discoveryService clearDiscoveryLog];
    [self.discoveryLogTableView reloadData];
}

- (void)buildSecurityDebugPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView *stack = [self verticalStack];
    [stack addArrangedSubview:LSLabel(NSLocalizedString(@"App Transfer Identity", nil), [NSFont boldSystemFontOfSize:16], nil)];
    [stack addArrangedSubview:LSLabel([NSString stringWithFormat:NSLocalizedString(@"SHA-256 Fingerprint %@", nil), self.identityManager.fingerprint ?: NSLocalizedString(@"Unavailable", nil)], nil, nil)];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Copy Fingerprint", nil), self, @selector(copyLocalFingerprint:))];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"View Certificate…", nil), self, @selector(showLocalCertificate:))];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Export Identity…", nil), self, @selector(exportSecurityIdentity:))];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Reset Security Identity…", nil), self, @selector(resetSecurityIdentity:))];
    [stack addArrangedSubview:LSLabel(self.settingsStore.usesHTTPS ? NSLocalizedString(@"App transfers use mutual TLS.", nil) : NSLocalizedString(@"App transfers use plain HTTP.", nil), nil, [NSColor grayColor])];
    [stack addArrangedSubview:LSLabel(self.settingsStore.usesWebHTTPS ? NSLocalizedString(@"Browser links use HTTPS on a separate port.", nil) : NSLocalizedString(@"Browser links use HTTP on a separate port.", nil), nil, [NSColor grayColor])];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [page addSubview:stack];
    NSDictionary *views = NSDictionaryOfVariableBindings(stack);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[stack]|" options:0 metrics:nil views:views]];
    [page addConstraint:[NSLayoutConstraint constraintWithItem:stack attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual toItem:page attribute:NSLayoutAttributeCenterY multiplier:1 constant:0]];
    [self placePage:page];
}

- (void)copyLocalFingerprint:(id)sender {
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:self.identityManager.fingerprint ?: @"" forType:NSPasteboardTypeString];
}

- (void)showLocalCertificate:(id)sender {
    NSString *base64 = [self.identityManager.certificateData base64EncodedStringWithOptions:NSDataBase64Encoding64CharacterLineLength];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"LocalSend TLS Certificate", nil);
    NSTextView *text = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 560, 260)];
    text.string = [NSString stringWithFormat:@"-----BEGIN CERTIFICATE-----\n%@\n-----END CERTIFICATE-----", base64 ?: @""];
    text.editable = NO;
    text.selectable = YES;
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 260)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = text;
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:NSLocalizedString(@"Copy Certificate", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        [pasteboard setString:text.string forType:NSPasteboardTypeString];
    }];
}

- (void)exportSecurityIdentity:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = @"LocalSend-identity.pem";
    panel.title = NSLocalizedString(@"Export LocalSend identity", nil);
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSInteger result) {
        if (result != NSModalResponseOK || !panel.URL) return;
        NSError *error = nil;
        if (![self.identityManager exportPrivateKey:panel.URL error:&error]) {
            [[NSAlert alertWithError:error] beginSheetModalForWindow:self.window completionHandler:nil];
            return;
        }
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:panel.URL.path error:nil];
        [self addDiagnostic:NSLocalizedString(@"LocalSend device identity exported.", nil)];
    }];
}

- (void)resetSecurityIdentity:(id)sender {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSCriticalAlertStyle;
    alert.messageText = NSLocalizedString(@"Reset this Mac's LocalSend identity?", nil);
    alert.informativeText = NSLocalizedString(@"This creates a new HTTPS certificate fingerprint. Other LocalSend devices will treat this Mac as a different device until you trust it again.", nil);
    [alert addButtonWithTitle:NSLocalizedString(@"Reset Identity", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSError *error = nil;
        [self.discoveryService stop];
        [self.httpServer stop];
        if (![self.identityManager resetIdentity:&error]) {
            [[NSAlert alertWithError:error] beginSheetModalForWindow:self.window completionHandler:nil];
            [self startReceiver];
            return;
        }
        [self.discoveryService updateFingerprint:self.identityManager.fingerprint];
        [self restartNetworkServices];
        [self addDiagnostic:NSLocalizedString(@"LocalSend TLS identity was reset.", nil)];
        [self buildSecurityDebugPage];
    }];
}

- (void)buildTroubleshootingPage {
    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(8, 0, 12, 0);
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"This Mac cannot discover nearby devices", nil))];
    [stack addArrangedSubview:LSWrappingLabel(NSLocalizedString(@"Confirm the devices are on the same local network, use the same port and multicast group, and allow LocalSend EC through the firewall. The router must allow communication between wireless clients.", nil), 570, nil)];
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Announce Now", nil), self, @selector(refreshDevices:))];
    NSButton *firewall = LSButton(NSLocalizedString(@"Open Firewall Settings…", nil), self, @selector(openFirewallSettings:));
    [stack addArrangedSubview:firewall];
    [stack setCustomSpacing:22 afterView:firewall];
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"This Mac cannot receive files", nil))];
    [stack addArrangedSubview:LSWrappingLabel([NSString stringWithFormat:NSLocalizedString(@"Allow UDP on app port %@, TCP on app port %@, and TCP on browser port %@.", nil), [NSString stringWithFormat:@"%lu", (unsigned long)self.settingsStore.port], [NSString stringWithFormat:@"%lu", (unsigned long)self.settingsStore.port], [NSString stringWithFormat:@"%lu", (unsigned long)self.settingsStore.webPort]], 570, nil)];
    NSButton *interfaces = LSButton(NSLocalizedString(@"Network Interfaces…", nil), self, @selector(showNetworkInterfaces:));
    [stack addArrangedSubview:interfaces];
    [stack setCustomSpacing:22 afterView:interfaces];
    [stack addArrangedSubview:LSSectionHeading(NSLocalizedString(@"Connection fails when manually entering an address", nil))];
    [stack addArrangedSubview:LSWrappingLabel(NSLocalizedString(@"Check that both devices use compatible encryption settings and that their advertised certificate fingerprints match. You can compare the LocalSend EC fingerprint in Security.", nil), 570, nil)];
    [self placePage:LSScrollForStack(stack, NO)];
}

- (void)buildDebugPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    NSStackView *stack = [self verticalStack];
    size_t machineLength = 0;
    sysctlbyname("hw.machine", NULL, &machineLength, NULL, 0);
    NSMutableData *machineData = [NSMutableData dataWithLength:machineLength];
    NSString *machine = @"Unknown";
    if (machineLength && sysctlbyname("hw.machine", machineData.mutableBytes, &machineLength, NULL, 0) == 0) {
        machine = [NSString stringWithUTF8String:machineData.bytes] ?: machine;
    }
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSArray *items = @[
        @[NSLocalizedString(@"Application", nil), info[@"CFBundleDisplayName"] ?: @"LocalSend EC"],
        @[NSLocalizedString(@"Version", nil), info[@"CFBundleShortVersionString"] ?: @""],
        @[NSLocalizedString(@"System", nil), [NSProcessInfo processInfo].operatingSystemVersionString],
        @[NSLocalizedString(@"Architecture", nil), machine],
        @[NSLocalizedString(@"Bundle Path", nil), NSBundle.mainBundle.bundlePath],
        @[NSLocalizedString(@"Executable Path", nil), NSBundle.mainBundle.executablePath ?: @""],
        @[NSLocalizedString(@"Arguments", nil), [[NSProcessInfo processInfo].arguments componentsJoinedByString:@" "]],
        @[NSLocalizedString(@"Settings Path", nil), [[[NSFileManager defaultManager] URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Preferences/org.localsend.ec.plist"].path]
    ];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSArray<NSString *> *item in items) {
        [lines addObject:[NSString stringWithFormat:@"%@\t%@", item[0], item[1]]];
        NSStackView *row = [NSStackView stackViewWithViews:@[LSLabel(item[0], [NSFont boldSystemFontOfSize:12], [NSColor secondaryLabelColor]), LSLabel(item[1], nil, nil)]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.spacing = 12;
        [stack addArrangedSubview:row];
    }
    [stack addArrangedSubview:LSButton(NSLocalizedString(@"Copy Runtime Information", nil), self, @selector(copyRuntimeInformation:))];
    stack.identifier = [lines componentsJoinedByString:@"\n"];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = stack;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [page addSubview:scroll];
    NSDictionary *views = NSDictionaryOfVariableBindings(scroll);
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|[scroll]|" options:0 metrics:nil views:views]];
    [page addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|[scroll]|" options:0 metrics:nil views:views]];
    [self placePage:page];
}

- (void)copyRuntimeInformation:(id)sender {
    for (NSView *page in self.pageHost.subviews) {
        for (NSScrollView *scroll in page.subviews) {
            if (![scroll isKindOfClass:[NSScrollView class]]) continue;
            NSStackView *stack = (NSStackView *)scroll.documentView;
            if (![stack isKindOfClass:[NSStackView class]] || !stack.identifier.length) continue;
            NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
            [pasteboard clearContents];
            [pasteboard setString:stack.identifier forType:NSPasteboardTypeString];
            return;
        }
    }
}

- (void)openFirewallSettings:(id)sender {
    [[NSWorkspace sharedWorkspace] openFile:@"/System/Library/PreferencePanes/Security.prefPane"];
}

- (void)buildAboutPage {
    NSView *page = [[NSView alloc] initWithFrame:NSZeroRect];
    NSImageView *logo = [[NSImageView alloc] initWithFrame:NSZeroRect];
    NSString *path = [[NSBundle mainBundle] pathForResource:@"LocalSendEC-1024" ofType:@"png"];
    if (path) logo.image = [[NSImage alloc] initWithContentsOfFile:path];
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    logo.accessibilityElement = NO;
    [logo.widthAnchor constraintEqualToConstant:112].active = YES;
    [logo.heightAnchor constraintEqualToConstant:112].active = YES;

    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *version = info[@"CFBundleShortVersionString"] ?: @"";
    NSColor *secondary = [NSColor secondaryLabelColor];
    NSTextField *projectCredit = LSLabel(NSLocalizedString(@"Unofficial LocalSend port", nil), nil, secondary);
    NSTextField *credit = LSLabel(NSLocalizedString(@"Backported by SalinX", nil), nil, secondary);
    NSStackView *links = LSControls(@[
        LSButton(NSLocalizedString(@"Open LocalSend", nil), self, @selector(openLocalSendWebsite:)),
        LSButton(@"LocalSend GitHub", self, @selector(openLocalSendSource:)),
        LSButton(NSLocalizedString(@"License Notices…", nil), self, @selector(openLicenseNotices:))
    ]);
    NSStackView *stack = [NSStackView stackViewWithViews:@[
        logo,
        LSLabel(@"LocalSend EC", [NSFont boldSystemFontOfSize:24], nil),
        LSLabel([NSString stringWithFormat:NSLocalizedString(@"Version %@", nil), version], nil, secondary),
        projectCredit,
        credit,
        LSLabel(NSLocalizedString(@"Native LocalSend port for OS X El Capitan", nil), nil, secondary),
        links
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 12;
    [stack setCustomSpacing:4 afterView:projectCredit];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [page addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:page.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:page.centerYAnchor]
    ]];
    [self placePage:page];
}


- (void)openLocalSendWebsite:(id)sender { [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://localsend.org"]]; }
- (void)openLocalSendSource:(id)sender { [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/localsend/localsend"]]; }
- (void)openLocalSendHelp:(id)sender { [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://localsend.org"]]; }
- (void)openLicenseNotices:(id)sender { NSString *path = [[NSBundle mainBundle] pathForResource:@"THIRD_PARTY_NOTICES" ofType:@"txt"]; if (path.length) [[NSWorkspace sharedWorkspace] openFile:path]; }

- (void)showTroubleshooting:(id)sender {
    if (![self.currentSection isEqualToString:@"Troubleshooting"])
        self.troubleshootingHome = [self.currentSection isEqualToString:@"Send"] ? @"Send" : @"More";
    [self showSectionNamed:@"Troubleshooting"];
}

- (NSStackView *)verticalControlStack {
    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6;
    return stack;
}

- (NSStackView *)settingsGroup:(NSString *)name inForm:(NSStackView *)form {
    NSStackView *group = [self verticalControlStack];
    NSTextField *heading = LSSectionHeading(name);
    [group addArrangedSubview:heading];
    [group setCustomSpacing:8 afterView:heading];
    [form addArrangedSubview:group];
    return group;
}

- (NSTextField *)settingsFieldWithValue:(NSString *)value {
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.stringValue = value ?: @"";
    field.delegate = self;
    return field;
}

- (NSSecureTextField *)settingsPINWithValue:(NSString *)value placeholder:(NSString *)placeholder {
    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    field.stringValue = value ?: @"";
    field.placeholderString = placeholder;
    field.delegate = self;
    return field;
}

- (NSPopUpButton *)settingsPopupWithTitles:(NSArray<NSString *> *)titles selected:(NSUInteger)index {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [popup addItemsWithTitles:titles];
    [popup selectItemAtIndex:index < titles.count ? (NSInteger)index : 0];
    popup.target = self;
    popup.action = @selector(settingsPopupChanged:);
    return popup;
}

- (void)updateSettingsDestination {
    NSString *destination = self.settingsStore.destination;
    self.destinationLabel.stringValue = destination.lastPathComponent ?: NSLocalizedString(@"Downloads", nil);
    self.destinationLabel.toolTip = [destination stringByAbbreviatingWithTildeInPath];
}

- (void)buildSettingsPage {
    NSStackView *form = [self verticalControlStack];
    form.spacing = 22;
    form.edgeInsets = NSEdgeInsetsMake(0, 0, 12, 0);
    NSMutableArray<NSView *> *advanced = [NSMutableArray array];

    NSStackView *general = [self settingsGroup:NSLocalizedString(@"General", nil) inForm:form];
    self.accentPopup = [self settingsPopupWithTitles:@[NSLocalizedString(@"Deep Teal", nil), NSLocalizedString(@"Indigo", nil),
        NSLocalizedString(@"Graphite", nil), NSLocalizedString(@"Coral", nil)]
        selected:[@[@"Teal", @"Indigo", @"Graphite", @"Coral"] indexOfObject:self.settingsStore.accentName]];
    self.accentPopup.target = self;
    self.accentPopup.action = @selector(accentChanged:);
    [general addArrangedSubview:[self settingsRow:NSLocalizedString(@"Accent color", nil) control:self.accentPopup width:210]];

    NSPopUpButton *language = [self settingsPopupWithTitles:@[NSLocalizedString(@"System Language", nil)] selected:0];
    language.lastItem.representedObject = @"";
    NSArray<NSString *> *locales = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleLocalizations"];
    NSLocale *locale = [NSLocale currentLocale];
    locales = [locales sortedArrayUsingComparator:^NSComparisonResult(NSString *first, NSString *second) {
        NSString *firstName = [locale displayNameForKey:NSLocaleIdentifier value:first] ?: first;
        NSString *secondName = [locale displayNameForKey:NSLocaleIdentifier value:second] ?: second;
        return [firstName localizedStandardCompare:secondName];
    }];
    NSString *selectedLanguage = [[NSUserDefaults standardUserDefaults] stringForKey:@"LocalSendLanguage"];
    for (NSString *identifier in locales) {
        if ([identifier isEqualToString:@"Base"]) continue;
        [language addItemWithTitle:[locale displayNameForKey:NSLocaleIdentifier value:identifier] ?: identifier];
        language.lastItem.representedObject = identifier;
        if ([identifier isEqualToString:selectedLanguage]) [language selectItem:language.lastItem];
    }
    language.target = self;
    language.action = @selector(changeLanguage:);
    [general addArrangedSubview:[self settingsRow:NSLocalizedString(@"Language", nil) control:language width:210]];
    self.settingsLanguageStatus = LSLabel(@"", [NSFont systemFontOfSize:11], [NSColor secondaryLabelColor]);
    NSView *languageStatusRow = [self settingsRow:nil control:self.settingsLanguageStatus width:0];
    [general addArrangedSubview:languageStatusRow];
    languageStatusRow.hidden = YES;

    NSStackView *windowOptions = [self verticalControlStack];
    self.alwaysOnTopCheckbox = [self checkbox:NSLocalizedString(@"Keep in front", nil) value:self.settingsStore.alwaysOnTop];
    self.saveWindowPlacementCheckbox = [self checkbox:NSLocalizedString(@"Save window placement", nil) value:self.settingsStore.saveWindowPlacement];
    self.minimizeCheckbox = [self checkbox:NSLocalizedString(@"Minimize to Dock", nil) value:self.settingsStore.minimizeToDock];
    [windowOptions addArrangedSubview:self.alwaysOnTopCheckbox];
    [windowOptions addArrangedSubview:self.saveWindowPlacementCheckbox];
    [windowOptions addArrangedSubview:self.minimizeCheckbox];
    [general addArrangedSubview:[self settingsRow:NSLocalizedString(@"Window", nil) control:windowOptions width:0]];
    NSStackView *loginOptions = [self verticalControlStack];
    [self addLoginSettingsToStack:loginOptions];
    [general addArrangedSubview:[self settingsRow:NSLocalizedString(@"Login", nil) control:loginOptions width:0]];

    NSStackView *receive = [self settingsGroup:NSLocalizedString(@"Receive", nil) inForm:form];
    self.quickSaveCheckbox = [self checkbox:NSLocalizedString(@"Automatically accept all requests", nil) value:self.settingsStore.quickSave];
    self.quickSaveFavoritesCheckbox = [self checkbox:NSLocalizedString(@"Automatically accept favorites", nil) value:self.settingsStore.quickSaveFromFavorites];
    NSStackView *acceptance = [self verticalControlStack];
    [acceptance addArrangedSubview:self.quickSaveCheckbox];
    [acceptance addArrangedSubview:self.quickSaveFavoritesCheckbox];
    [receive addArrangedSubview:[self settingsRow:NSLocalizedString(@"Automatic Acceptance", nil) control:acceptance width:0]];
    self.settingsReceivePIN = [self settingsPINWithValue:self.settingsStore.receivePIN placeholder:NSLocalizedString(@"Off when empty", nil)];
    [receive addArrangedSubview:[self settingsRow:NSLocalizedString(@"App receive PIN", nil) control:self.settingsReceivePIN width:210]];
    self.destinationLabel = LSLabel(@"", nil, [NSColor secondaryLabelColor]);
    self.destinationLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.destinationLabel.widthAnchor constraintLessThanOrEqualToConstant:190].active = YES;
    [self updateSettingsDestination];
    NSStackView *destination = LSControls(@[self.destinationLabel, LSButton(NSLocalizedString(@"Choose Folder…", nil), self, @selector(chooseDestination:))]);
    destination.alignment = NSLayoutAttributeFirstBaseline;
    [receive addArrangedSubview:[self settingsRow:NSLocalizedString(@"Save location", nil) control:destination width:0]];
    self.autoFinishCheckbox = [self checkbox:NSLocalizedString(@"Automatically finish transfers", nil) value:self.settingsStore.autoFinish];
    self.saveHistoryCheckbox = [self checkbox:NSLocalizedString(@"Save received items to history", nil) value:self.settingsStore.saveHistory];
    self.verifyChecksumCheckbox = [self checkbox:NSLocalizedString(@"Verify SHA-256 checksums", nil) value:self.settingsStore.verifyChecksums];
    NSStackView *receiveOptions = [self verticalControlStack];
    [receiveOptions addArrangedSubview:self.autoFinishCheckbox];
    [receiveOptions addArrangedSubview:self.saveHistoryCheckbox];
    [receiveOptions addArrangedSubview:self.verifyChecksumCheckbox];
    [advanced addObject:self.verifyChecksumCheckbox];
    [receive addArrangedSubview:[self settingsRow:NSLocalizedString(@"Transfers", nil) control:receiveOptions width:0]];
    self.receiveLinkAutoAcceptCheckbox = [self checkbox:NSLocalizedString(@"Automatically accept browser uploads", nil) value:self.settingsStore.receiveViaLinkAutoAccept];
    [receive addArrangedSubview:[self settingsRow:NSLocalizedString(@"Browser Sharing", nil) control:self.receiveLinkAutoAcceptCheckbox width:0]];

    NSStackView *send = [self settingsGroup:NSLocalizedString(@"Send", nil) inForm:form];
    self.settingsSendModePopup = [self settingsPopupWithTitles:@[NSLocalizedString(@"Single transfer", nil), NSLocalizedString(@"Multiple recipients", nil)]
        selected:self.settingsStore.sendMode ? 1 : 0];
    [send addArrangedSubview:[self settingsRow:NSLocalizedString(@"Send mode", nil) control:self.settingsSendModePopup width:210]];
    self.settingsSendPIN = [self settingsPINWithValue:self.settingsStore.sendPIN placeholder:NSLocalizedString(@"Optional destination PIN", nil)];
    NSView *sendPIN = [self settingsRow:NSLocalizedString(@"PIN for outgoing requests", nil) control:self.settingsSendPIN width:210];
    [send addArrangedSubview:sendPIN];
    [advanced addObject:sendPIN];
    self.shareLinkAutoAcceptCheckbox = [self checkbox:NSLocalizedString(@"Automatically accept browser downloads", nil) value:self.settingsStore.shareViaLinkAutoAccept];
    [send addArrangedSubview:[self settingsRow:NSLocalizedString(@"Browser Sharing", nil) control:self.shareLinkAutoAcceptCheckbox width:0]];
    self.createChecksumCheckbox = [self checkbox:NSLocalizedString(@"Include SHA-256 checksums when sending", nil) value:self.settingsStore.createChecksums];
    NSView *checksums = [self settingsRow:NSLocalizedString(@"Transfers", nil) control:self.createChecksumCheckbox width:0];
    [send addArrangedSubview:checksums];
    [advanced addObject:checksums];

    NSStackView *network = [self settingsGroup:NSLocalizedString(@"Network", nil) inForm:form];
    self.settingsDeviceName = [self settingsFieldWithValue:self.settingsStore.deviceName];
    self.settingsDeviceName.accessibilityLabel = NSLocalizedString(@"Device name", nil);
    [self.settingsDeviceName.widthAnchor constraintEqualToConstant:210].active = YES;
    NSStackView *name = LSControls(@[self.settingsDeviceName, LSButton(NSLocalizedString(@"New Name", nil), self, @selector(regenerateAlias:))]);
    name.alignment = NSLayoutAttributeFirstBaseline;
    [network addArrangedSubview:[self settingsRow:NSLocalizedString(@"Device name", nil) control:name width:0]];
    self.receiverButton = LSButton(@"", self, @selector(toggleReceiver:));
    self.restartReceiverButton = LSButton(NSLocalizedString(@"Restart Receiver", nil), self, @selector(restartReceiver:));
    NSStackView *receiver = LSControls(@[self.receiverButton, self.restartReceiverButton]);
    [network addArrangedSubview:[self settingsRow:NSLocalizedString(@"Receiver", nil) control:receiver width:0]];

    NSStackView *networkOptions = [self verticalControlStack];
    self.settingsDeviceTypePopup = [self settingsPopupWithTitles:@[NSLocalizedString(@"Desktop", nil), NSLocalizedString(@"Mobile", nil),
        NSLocalizedString(@"Web", nil), NSLocalizedString(@"Headless", nil), NSLocalizedString(@"Server", nil)]
        selected:[@[@"desktop", @"mobile", @"web", @"headless", @"server"] indexOfObject:self.settingsStore.deviceType]];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Device type", nil) control:self.settingsDeviceTypePopup width:210]];
    self.settingsDeviceModel = [self settingsFieldWithValue:self.settingsStore.deviceModel];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Device model", nil) control:self.settingsDeviceModel width:210]];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Network Interfaces", nil)
        control:LSButton(NSLocalizedString(@"Interfaces…", nil), self, @selector(showNetworkInterfaces:)) width:0]];
    self.encryptionCheckbox = [self checkbox:NSLocalizedString(@"Encrypt app-to-app transfers (HTTPS)", nil) value:self.settingsStore.encryptionEnabled];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Security", nil) control:self.encryptionCheckbox width:0]];
    self.settingsPort = [self settingsFieldWithValue:[@(self.settingsStore.port) stringValue]];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Port", nil) control:self.settingsPort width:90]];
    self.settingsMulticastGroup = [self settingsFieldWithValue:self.settingsStore.multicastGroup];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Multicast group", nil) control:self.settingsMulticastGroup width:210]];
    self.settingsDiscoveryTimeout = [self settingsFieldWithValue:[@(self.settingsStore.discoveryTimeout) stringValue]];
    [networkOptions addArrangedSubview:[self settingsRow:NSLocalizedString(@"Discovery timeout (ms)", nil) control:self.settingsDiscoveryTimeout width:90]];
    [network addArrangedSubview:networkOptions];
    [advanced addObject:networkOptions];

    NSStackView *browser = [self verticalControlStack];
    self.settingsWebMode = [self settingsPopupWithTitles:@[NSLocalizedString(@"Off", nil), NSLocalizedString(@"Share files for download", nil),
        NSLocalizedString(@"Receive files from browser", nil)] selected:[@[@"disabled", @"download", @"upload"] indexOfObject:self.settingsStore.webMode]];
    [browser addArrangedSubview:[self settingsRow:NSLocalizedString(@"Browser Sharing", nil) control:self.settingsWebMode width:230]];
    self.settingsWebPort = [self settingsFieldWithValue:[@(self.settingsStore.webPort) stringValue]];
    [browser addArrangedSubview:[self settingsRow:NSLocalizedString(@"Browser port", nil) control:self.settingsWebPort width:90]];
    self.settingsWebPIN = [self settingsPINWithValue:self.settingsStore.webPIN placeholder:NSLocalizedString(@"Use app receive PIN when empty", nil)];
    [browser addArrangedSubview:[self settingsRow:NSLocalizedString(@"Browser sharing PIN", nil) control:self.settingsWebPIN width:230]];
    self.webEncryptionCheckbox = [self checkbox:NSLocalizedString(@"Use HTTPS for browser links", nil) value:self.settingsStore.webEncryptionEnabled];
    [browser addArrangedSubview:[self settingsRow:nil control:self.webEncryptionCheckbox width:0]];
    [network addArrangedSubview:browser];
    [advanced addObject:browser];

    NSStackView *webRTC = [self verticalControlStack];
    self.webRTCCheckbox = [self checkbox:NSLocalizedString(@"Enable WebRTC (LocalSend Web)", nil) value:self.settingsStore.webRTCEnabled];
    [webRTC addArrangedSubview:[self settingsRow:NSLocalizedString(@"WebRTC", nil) control:self.webRTCCheckbox width:0]];
    self.signalingField = [self settingsFieldWithValue:self.settingsStore.signalingServer];
    self.stunField = [self settingsFieldWithValue:self.settingsStore.stunServer];
    [webRTC addArrangedSubview:[self settingsRow:NSLocalizedString(@"Signaling server", nil) control:self.signalingField width:316]];
    [webRTC addArrangedSubview:[self settingsRow:NSLocalizedString(@"STUN server", nil) control:self.stunField width:316]];
    [self updateWebRTCFields:self.webRTCCheckbox];
    [network addArrangedSubview:webRTC];
    [advanced addObject:webRTC];
    [network setCustomSpacing:14 afterView:networkOptions];
    [network setCustomSpacing:14 afterView:browser];
    [self updateReceiverControls];

    NSStackView *other = [self settingsGroup:NSLocalizedString(@"Other", nil) inForm:form];
    NSButton *about = LSButton(NSLocalizedString(@"About LocalSend EC", nil), self, @selector(openMoreDestination:));
    about.identifier = @"About";
    [other addArrangedSubview:[self settingsRow:NSLocalizedString(@"App", nil) control:about width:0]];
    [other addArrangedSubview:[self settingsRow:NSLocalizedString(@"Help", nil)
        control:LSButton(NSLocalizedString(@"Troubleshooting and Diagnostics…", nil), self, @selector(showMoreSection:)) width:0]];
    [other addArrangedSubview:[self settingsRow:nil control:LSControls(@[
        LSButton(NSLocalizedString(@"Privacy Policy", nil), self, @selector(openPrivacyPolicy:)),
        LSButton(NSLocalizedString(@"Terms of Use", nil), self, @selector(openTermsOfUse:))
    ]) width:0]];
    [other addArrangedSubview:[self settingsRow:nil control:LSControls(@[
        LSButton(NSLocalizedString(@"Support LocalSend", nil), self, @selector(openUpstreamSupport:)),
        LSButton(NSLocalizedString(@"Upstream Release Notes", nil), self, @selector(openUpstreamReleases:))
    ]) width:0]];
    self.advancedSettingsToggle = LSCheckbox(NSLocalizedString(@"Advanced Settings", nil), self,
        @selector(changeAdvancedSettings:), [[NSUserDefaults standardUserDefaults] boolForKey:@"LocalSendShowsAdvancedSettings"]);
    [other addArrangedSubview:[self settingsRow:nil control:self.advancedSettingsToggle width:0]];
    self.advancedSettingsViews = advanced;
    [self updateAdvancedSettingsVisibility];

    NSScrollView *scroll = LSScrollForStack(form, YES);
    scroll.accessibilityLabel = NSLocalizedString(@"Settings", nil);
    [self placePage:scroll];
}

- (void)updateWebRTCFields:(NSButton *)button {
    self.signalingField.enabled = self.stunField.enabled = button.state == NSOnState;
}

- (void)updateAdvancedSettingsVisibility {
    BOOL showsAdvanced = self.advancedSettingsToggle.state == NSOnState;
    for (NSView *view in self.advancedSettingsViews) view.hidden = !showsAdvanced;
}

- (void)changeAdvancedSettings:(NSButton *)button {
    [[NSUserDefaults standardUserDefaults] setBool:button.state == NSOnState forKey:@"LocalSendShowsAdvancedSettings"];
    [self updateAdvancedSettingsVisibility];
    [self.window recalculateKeyViewLoop];
    if (button.window) [button scrollRectToVisible:button.bounds];
}

- (void)openPrivacyPolicy:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://localsend.org/privacy"]];
}

- (void)openTermsOfUse:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"]];
}

- (void)openUpstreamSupport:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://localsend.org/donate"]];
}

- (void)openUpstreamReleases:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/localsend/localsend/releases"]];
}

- (void)chooseFiles:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    [self showSectionNamed:@"Send"];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = YES;
    panel.resolvesAliases = YES;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSInteger result) {
        if (result == NSModalResponseOK && panel.URLs.count) [self addFilesToSelection:panel.URLs];
        else self.shareFilesAfterSelection = NO;
    }];
}
- (void)composeMessage:(id)sender {
    [self showSectionNamed:@"Send"];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Send a Message", nil);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 420, 150)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
    text.autoresizingMask = NSViewWidthSizable;
    text.textContainer.widthTracksTextView = YES;
    text.string = self.pendingMessage ?: @"";
    scroll.documentView = text;
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:NSLocalizedString(@"Add Message", nil)].keyEquivalent = @"";
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)].keyEquivalent = @"\033";
    alert.window.initialFirstResponder = text;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn || !text.string.length) return;
        self.pendingMessage = text.string;
        self.pendingFileURLs = @[];
        [self updateFileSelection];
    }];
}
- (NSArray<LSDevice *> *)selectedDevices {
    NSMutableArray<LSDevice *> *selected = [NSMutableArray array];
    [self.deviceTableView.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        if (index >= self.devices.count) return;
        [selected addObject:self.devices[index]];
    }];
    return selected;
}

- (LSDevice *)selectedDevice {
    return [self selectedDevices].firstObject;
}

- (void)updateSendButton {
    self.sendButton.enabled = [self.currentSection isEqualToString:@"Send"] && !self.sending &&
        (self.pendingFileURLs.count || self.pendingMessage.length) && [self selectedDevices].count;
    self.cancelButton.enabled = self.sending;
}

- (void)recordSentHistoryToDevice:(LSDevice *)device files:(NSArray<NSURL *> *)files message:(NSString *)message {
    if (!self.settingsStore.saveHistory) return;
    if (message != nil) {
        [self.settingsStore addHistoryEntry:@{@"fileName": NSLocalizedString(@"Message", nil), @"message": message,
            @"senderAlias": device.alias, @"direction": @"sent", @"date": [NSDate date], @"isMessage": @YES}];
        return;
    }
    for (NSURL *fileURL in files) {
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
        [self.settingsStore addHistoryEntry:@{@"fileName": fileURL.lastPathComponent, @"path": fileURL.path,
            @"senderAlias": device.alias, @"direction": @"sent", @"date": [NSDate date],
            @"size": attributes[NSFileSize] ?: @0, @"fileType": fileURL.pathExtension}];
    }
}

- (void)beginSendingToDevices:(NSArray<LSDevice *> *)devices message:(NSString *)message {
    if (self.sending || !devices.count) return;
    [self.autoFinishTimer invalidate];
    self.autoFinishTimer = nil;
    self.sending = YES;
    NSArray<NSURL *> *files = self.pendingFileURLs;
    NSMutableArray<LSTransfer *> *transfers = [NSMutableArray arrayWithCapacity:devices.count];
    for (LSDevice *device in devices) {
        LSTransfer *transfer = [[LSTransfer alloc] init];
        transfer.device = device;
        transfer.peer = device.alias;
        transfer.message = message != nil;
        transfer.startDate = [NSDate date];
        transfer.status = NSLocalizedString(@"Waiting for the recipient…", nil);
        transfer.client = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager
                                                           deviceName:self.settingsStore.deviceName settingsStore:self.settingsStore];
        transfer.client.webRTCBridge = self.webRTC;
        transfer.client.discoveryService = self.discoveryService;
        [transfers addObject:transfer];
    }
    self.outgoingTransfers = transfers;
    [self showTransfer:transfers.firstObject];
    [self updateSendButton];
    __weak typeof(self) weakSelf = self;
    for (LSTransfer *transfer in transfers) {
        __weak LSTransfer *weakTransfer = transfer;
        transfer.client.filesHandler = ^(NSArray<NSDictionary *> *items) {
            LSTransfer *item = weakTransfer;
            item.files = [weakSelf sortedTransferFiles:items];
            item.totalFiles = item.files.count;
            item.totalBytes = 0;
            for (NSDictionary *file in item.files) item.totalBytes += [file[@"size"] unsignedLongLongValue];
            [weakSelf updateTransferDisplay];
        };
        transfer.client.fileProgressHandler = ^(NSString *fileID, unsigned long long bytes, BOOL completed) {
            LSTransfer *item = weakTransfer;
            item.fileBytes[fileID] = @(bytes);
            if (completed) [item.completedIDs addObject:fileID];
        };
        LSHTTPClientProgressHandler progress = ^(NSUInteger done, NSUInteger total, unsigned long long sent, unsigned long long bytes) {
            LSTransfer *item = weakTransfer;
            if (item.finished) return;
            item.status = nil;
            item.completedFiles = done;
            item.totalFiles = total;
            item.bytes = sent;
            item.totalBytes = bytes;
            [weakSelf updateTransferDisplay];
        };
        LSHTTPClientCompletionHandler finish = ^(NSError *error) {
            LSTransfer *item = weakTransfer;
            if (!item) return;
            item.finished = YES;
            item.endDate = [NSDate date];
            item.failed = error != nil;
            item.status = error ? error.localizedDescription : NSLocalizedString(@"Sent", nil);
            if (!error) {
                item.completedFiles = item.totalFiles;
                item.bytes = item.totalBytes;
                for (NSDictionary *file in item.files) [item.completedIDs addObject:file[@"id"]];
                [weakSelf recordSentHistoryToDevice:item.device files:item.client.completedFileURLs message:message];
            }
            [weakSelf addDiagnostic:[NSString stringWithFormat:@"%@ · %@", item.device.alias, item.status]];
            [weakSelf updateTransferDisplay];
            [weakSelf outgoingTransferDidEnd:message == nil files:files];
        };
        if (message) [transfer.client sendMessage:message toDevice:transfer.device progress:progress completion:finish];
        else [transfer.client sendFiles:files toDevice:transfer.device progress:progress completion:finish];
    }
}

- (void)outgoingTransferDidEnd:(BOOL)sentFiles files:(NSArray<NSURL *> *)files {
    BOOL allSucceeded = YES;
    for (LSTransfer *transfer in self.outgoingTransfers) {
        if (!transfer.finished) { [self updateTransferDisplay]; return; }
        allSucceeded = allSucceeded && !transfer.failed;
    }
    self.sending = NO;
    if (allSucceeded && sentFiles && !self.settingsStore.sendMode && [self.pendingFileURLs isEqualToArray:files]) {
        self.pendingFileURLs = @[];
    }
    [self updateTransferDisplay];
    [self updateSendButton];
    if (allSucceeded && self.displayedTransfer.client) [self scheduleTransferDismissal:self.displayedTransfer];
    [self applyPendingServiceChanges];
}

- (void)sendFiles:(id)sender {
    NSArray<LSDevice *> *devices = [self selectedDevices];
    if (!devices.count || self.sending || (!self.pendingFileURLs.count && !self.pendingMessage.length)) { NSBeep(); return; }
    NSString *message = self.pendingMessage;
    self.pendingMessage = nil;
    [self beginSendingToDevices:devices message:message];
}

- (void)cancelTransfer:(id)sender {
    for (LSTransfer *transfer in self.outgoingTransfers) [transfer.client cancel];
}

- (void)httpServer:(LSHTTPServer *)server peerAtHost:(NSString *)host fingerprint:(NSString *)fingerprint cancelledSession:(NSString *)sessionID {
    for (LSTransfer *transfer in self.outgoingTransfers) {
        if ([transfer.client cancelFromPeerAtHost:host fingerprint:fingerprint sessionID:sessionID]) break;
    }
}

- (NSArray<NSDictionary *> *)sortedTransferFiles:(NSArray<NSDictionary *> *)files {
    NSPredicate *valid = [NSPredicate predicateWithBlock:^BOOL(NSDictionary *file, NSDictionary *bindings) {
        return [file[@"id"] isKindOfClass:[NSString class]] && [file[@"fileName"] isKindOfClass:[NSString class]];
    }];
    return [[files filteredArrayUsingPredicate:valid] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"fileName"] localizedStandardCompare:right[@"fileName"]];
    }];
}

- (LSTransfer *)beginReceivingSession:(NSString *)sessionID senderInfo:(NSDictionary *)senderInfo
                               files:(NSDictionary *)files destination:(NSString *)destination {
    LSTransfer *transfer = [[LSTransfer alloc] init];
    transfer.sessionID = sessionID;
    transfer.peer = [senderInfo[@"alias"] isKindOfClass:[NSString class]] ? senderInfo[@"alias"] : NSLocalizedString(@"LocalSend device", nil);
    transfer.destination = destination ?: self.settingsStore.destination;
    transfer.startDate = [NSDate date];
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:files.count];
    for (NSString *fileID in files) {
        NSMutableDictionary *file = [files[fileID] mutableCopy];
        file[@"id"] = fileID;
        [items addObject:file];
        transfer.totalBytes += [file[@"size"] unsignedLongLongValue];
    }
    transfer.files = [self sortedTransferFiles:items];
    transfer.totalFiles = transfer.files.count;
    self.incomingTransfers[sessionID] = transfer;
    [self showTransfer:transfer];
    return transfer;
}

- (void)finishIncomingTransfer:(LSTransfer *)transfer state:(LSReceiveState)state message:(NSString *)message {
    if (!transfer) return;
    transfer.finished = YES;
    transfer.failed = state != LSReceiveStateFinished;
    transfer.endDate = [NSDate date];
    transfer.status = message;
    [self.incomingTransfers removeObjectForKey:transfer.sessionID];
    [self reloadTransferPicker];
    [self scheduleTransferDismissal:transfer];
}

- (void)httpServer:(LSHTTPServer *)server didUpdateReceiveSession:(NSString *)sessionID
       senderInfo:(NSDictionary *)senderInfo files:(NSDictionary *)files receivedBytesByFile:(NSDictionary *)receivedBytesByFile
    completedFiles:(NSSet *)completedFiles destination:(NSString *)destination state:(LSReceiveState)state {
    LSTransfer *transfer = self.incomingTransfers[sessionID];
    if (!transfer && state == LSReceiveStateActive)
        transfer = [self beginReceivingSession:sessionID senderInfo:senderInfo files:files destination:destination];
    if (!transfer) return;
    [transfer.fileBytes setDictionary:receivedBytesByFile];
    [transfer.completedIDs setSet:completedFiles];
    transfer.completedFiles = completedFiles.count;
    transfer.bytes = 0;
    for (NSNumber *count in receivedBytesByFile.allValues) transfer.bytes += count.unsignedLongLongValue;
    if (state != LSReceiveStateActive) {
        NSString *status = state == LSReceiveStateFinished ? NSLocalizedString(@"Received", nil) :
            (state == LSReceiveStateCancelled ? NSLocalizedString(@"Receive cancelled", nil) : NSLocalizedString(@"Receive interrupted", nil));
        [self finishIncomingTransfer:transfer state:state message:status];
        [self applyPendingServiceChanges];
    }
    [self updateTransferDisplay];
}

- (void)refreshDevices:(id)sender {
    if (!self.httpServer.running) return;
    self.statusLabel.stringValue = NSLocalizedString(@"Searching for devices…", nil);
    [self.discoveryService announce];
    self.subnetScanRequestedByRefresh = YES;
    [self scheduleSubnetScan];
}

- (void)connectByAddress:(id)sender {
    NSAlert *alert = [[NSAlert alloc] init]; alert.messageText = NSLocalizedString(@"Connect to a LocalSend Device", nil); alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"Enter an IP address with optional port, or a numeric hashtag. Default port %lu.", nil), (unsigned long)self.settingsStore.port];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 330, 24)]; field.placeholderString = @"192.168.1.25 or #123"; alert.accessoryView = field; [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Connect", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) { if (response == NSAlertSecondButtonReturn) [self probeAddress:field.stringValue addFavorite:NO]; }];
}

- (void)addFavoriteByAddress:(id)sender {
    NSAlert *alert = [[NSAlert alloc] init]; alert.messageText = NSLocalizedString(@"Add a Favorite Device", nil); NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 330, 24)]; field.placeholderString = NSLocalizedString(@"IP address or hashtag", nil); alert.accessoryView = field; [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Add Favorite", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) { if (response == NSAlertSecondButtonReturn) [self probeAddress:field.stringValue addFavorite:YES]; }];
}

- (BOOL)parsePort:(NSString *)value result:(NSUInteger *)port {
    if (value.length == 0 || port == NULL) return NO;
    NSScanner *scanner = [NSScanner scannerWithString:value];
    unsigned long long parsed = 0;
    if (![scanner scanUnsignedLongLong:&parsed] || !scanner.isAtEnd || parsed == 0 || parsed > UINT16_MAX) return NO;
    *port = (NSUInteger)parsed;
    return YES;
}

- (void)probeAddress:(NSString *)address addFavorite:(BOOL)addFavorite {
    NSString *input = [[address stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] stringByReplacingOccurrencesOfString:@"#" withString:@""];
    NSUInteger port = self.settingsStore.port;
    NSString *hostInput = input;
    if ([input hasPrefix:@"["]) {
        NSRange closingBracket = [input rangeOfString:@"]"];
        if (closingBracket.location == NSNotFound) {
            self.statusLabel.stringValue = NSLocalizedString(@"Enter a valid IP address.", nil);
            return;
        }
        hostInput = [[input substringToIndex:closingBracket.location] substringFromIndex:1];
        NSString *suffix = [input substringFromIndex:NSMaxRange(closingBracket)];
        if (suffix.length) {
            if (![suffix hasPrefix:@":"] || ![self parsePort:[suffix substringFromIndex:1] result:&port]) {
                self.statusLabel.stringValue = NSLocalizedString(@"Enter a valid port from 1 to 65535.", nil);
                return;
            }
        }
        hostInput = [hostInput stringByReplacingOccurrencesOfString:@"%25" withString:@"%"];
    } else {
        NSArray<NSString *> *colonParts = [input componentsSeparatedByString:@":"];
        if (colonParts.count == 2) {
            if (![self parsePort:colonParts[1] result:&port]) {
                self.statusLabel.stringValue = NSLocalizedString(@"Enter a valid port from 1 to 65535.", nil);
                return;
            }
            hostInput = colonParts[0];
        } else if (colonParts.count > 2) {
            hostInput = input;
        }
    }
    NSMutableArray<NSString *> *hosts = [NSMutableArray array];
    if ([hostInput containsString:@"."] || [hostInput containsString:@":"]) {
        if ([hostInput containsString:@":"]) {
            NSString *addressPart = [[hostInput componentsSeparatedByString:@"%"] firstObject];
            struct in6_addr ipv6Address;
            if (inet_pton(AF_INET6, addressPart.UTF8String, &ipv6Address) != 1) {
                self.statusLabel.stringValue = NSLocalizedString(@"Enter a valid IPv6 address.", nil);
                return;
            }
        }
        [hosts addObject:hostInput];
    }
    else {
        input = hostInput;
        NSScanner *scanner = [NSScanner scannerWithString:input]; int suffix = 0;
        if (![scanner scanInt:&suffix] || !scanner.isAtEnd || suffix < 0 || suffix > 255) { self.statusLabel.stringValue = NSLocalizedString(@"Enter a valid IP address or hashtag.", nil); return; }
        for (NSString *prefix in [self localIPv4Prefixes]) [hosts addObject:[NSString stringWithFormat:@"%@.%d", prefix, suffix]];
    }
    if (!hosts.count || self.probing) return;
    self.probing = YES; self.statusLabel.stringValue = NSLocalizedString(@"Connecting to device…", nil);
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t resultQueue = dispatch_queue_create("org.localsend.ec.address-probe", DISPATCH_QUEUE_SERIAL);
    __block LSDevice *found = nil; __block NSError *lastError = nil;
    for (NSString *host in hosts) {
        dispatch_group_enter(group);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            LSHTTPClient *probe = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager deviceName:self.settingsStore.deviceName settingsStore:self.settingsStore];
            [probe probeHost:host port:port completion:^(LSDevice *device, NSError *error) {
                dispatch_async(resultQueue, ^{ if (device && !found) found = device; if (error) lastError = error; dispatch_group_leave(group); });
            }];
        });
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        self.probing = NO;
        if (!found) { self.statusLabel.stringValue = lastError.localizedDescription ?: NSLocalizedString(@"The device did not respond.", nil); [self addDiagnostic:self.statusLabel.stringValue]; return; }
        [self selectConnectedDevice:found];
        [self.discoveryService recordOutboundConnectionToDevice:found error:nil];
        self.statusLabel.stringValue = [NSString stringWithFormat:NSLocalizedString(@"Connected to %@", nil), found.alias];
        if (addFavorite) [self storeFavorite:found];
        [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Manual connection · %@ · %@", nil), found.alias, found.host]];
    });
}

- (NSArray<NSString *> *)localIPv4Addresses {
    NSMutableArray *addresses = [NSMutableArray array];
    for (NSDictionary *interface in [self.settingsStore activeNetworkInterfaces]) {
        if (![self.settingsStore allowsInterfaceNamed:interface[@"name"] addresses:interface[@"addresses"]]) continue;
        for (NSString *address in interface[@"addresses"]) {
            if (![address containsString:@":"]) [addresses addObject:address];
        }
    }
    return addresses;
}

- (NSArray<NSString *> *)localIPv4Prefixes {
    NSMutableArray *prefixes = [NSMutableArray array]; struct ifaddrs *interfaces = NULL; if (getifaddrs(&interfaces) != 0) return prefixes;
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_addr || !item->ifa_netmask || item->ifa_addr->sa_family != AF_INET || !(item->ifa_flags & IFF_UP) || (item->ifa_flags & IFF_LOOPBACK)) continue;
        char ipText[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, &((struct sockaddr_in *)item->ifa_addr)->sin_addr, ipText, sizeof(ipText)) ||
            ![[self localIPv4Addresses] containsObject:[NSString stringWithUTF8String:ipText]]) continue;
        uint32_t ip = ntohl(((struct sockaddr_in *)item->ifa_addr)->sin_addr.s_addr); uint32_t mask = ntohl(((struct sockaddr_in *)item->ifa_netmask)->sin_addr.s_addr);
        if (mask != 0xFFFFFF00U) continue;
        struct in_addr network = {.s_addr = htonl(ip & mask)}; char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &network, text, sizeof(text))) { NSString *address = [NSString stringWithUTF8String:text]; NSRange dot = [address rangeOfString:@"." options:NSBackwardsSearch]; if (dot.location != NSNotFound) [prefixes addObject:[address substringToIndex:dot.location]]; }
    }
    freeifaddrs(interfaces); return prefixes;
}

- (void)scheduleSubnetScan {
    if (self.subnetScanScheduled || self.subnetScanInProgress || self.receiverPaused) return;
    self.subnetScanScheduled = YES;
    NSUInteger generation = self.networkRestartGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.settingsStore.discoveryTimeout * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (generation != self.networkRestartGeneration) return;
        self.subnetScanScheduled = NO;
        BOOL requestedByRefresh = self.subnetScanRequestedByRefresh;
        self.subnetScanRequestedByRefresh = NO;
        if (self.receiverPaused || (!requestedByRefresh && self.devices.count)) return;
        [self scanLocalSubnet];
    });
}

- (void)scanLocalSubnet {
    if (self.subnetScanInProgress) return;
    self.subnetScanInProgress = YES;
    NSMutableOrderedSet<NSString *> *hosts = [NSMutableOrderedSet orderedSet];
    NSSet *localAddresses = [NSSet setWithArray:[self localIPv4Addresses]];
    for (NSString *prefix in [self localIPv4Prefixes]) {
        for (NSUInteger host = 1; host < 255; host++) {
            NSString *address = [NSString stringWithFormat:@"%@.%lu", prefix, (unsigned long)host];
            if (![localAddresses containsObject:address]) [hosts addObject:address];
        }
    }
    NSUInteger generation = self.networkRestartGeneration;
    dispatch_group_t group = dispatch_group_create();
    NSArray<NSString *> *addresses = hosts.array;
    NSUInteger workers = MIN((NSUInteger)16, addresses.count);
    for (NSUInteger index = 0; index < workers; index++) {
        dispatch_group_enter(group);
        [self probeSubnetAddresses:addresses atIndex:index stride:workers generation:generation group:group];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (generation != self.networkRestartGeneration) return;
        self.subnetScanInProgress = NO;
        [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Subnet scan finished after checking %lu addresses.", nil), (unsigned long)hosts.count]];
        if (self.subnetScanRequestedByRefresh) [self scheduleSubnetScan];
    });
}

- (void)probeSubnetAddresses:(NSArray<NSString *> *)addresses atIndex:(NSUInteger)index stride:(NSUInteger)stride
                  generation:(NSUInteger)generation group:(dispatch_group_t)group {
    if (index >= addresses.count || generation != self.networkRestartGeneration) {
        dispatch_group_leave(group);
        return;
    }
    LSHTTPClient *probe = [[LSHTTPClient alloc] initWithIdentityManager:self.identityManager deviceName:self.settingsStore.deviceName settingsStore:self.settingsStore];
    [probe probeHost:addresses[index] port:self.settingsStore.port completion:^(LSDevice *device, NSError *error) {
        if (device && generation == self.networkRestartGeneration) {
            [self.discoveryService recordOutboundConnectionToDevice:device error:nil];
            [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Subnet scan found %@ at %@", nil), device.alias, device.host]];
        }
        [self probeSubnetAddresses:addresses atIndex:index + stride stride:stride generation:generation group:group];
    }];
}

- (void)restartNetworkServices {
    self.pendingDeviceSelection = nil;
    self.subnetScanScheduled = NO;
    self.subnetScanRequestedByRefresh = NO;
    self.subnetScanInProgress = NO;
    [self.discoveryService stop];
    [self.httpServer stop];
    [self.httpServer updateDeviceName:self.settingsStore.deviceName];
    [self.discoveryService updateDeviceName:self.settingsStore.deviceName];
    NSUInteger generation = ++self.networkRestartGeneration;
    [self updateReceiverControls];
    if (self.receiverPaused) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == self.networkRestartGeneration) [self startReceiver];
    });
}

- (void)startReceiver {
    NSError *error = nil;
    if ([self.httpServer start:&error]) {
        [self.discoveryService start];
    } else {
        self.statusLabel.stringValue = error.localizedDescription ?: NSLocalizedString(@"Network service could not restart.", nil);
        [self addDiagnostic:self.statusLabel.stringValue];
    }
    [self updateReceiverControls];
    if (self.httpServer.running) [self scheduleSubnetScan];
}

- (void)toggleReceiver:(id)sender {
    self.receiverPaused = self.httpServer.running;
    [self restartNetworkServices];
}

- (void)restartReceiver:(id)sender {
    self.receiverPaused = NO;
    [self restartNetworkServices];
}

- (void)updateReceiverControls {
    BOOL running = self.httpServer.running;
    NSString *title = running ? NSLocalizedString(@"Stop Receiver", nil) : NSLocalizedString(@"Start Receiver", nil);
    self.receiverButton.title = title;
    self.receivePageToggle.title = title;
    self.restartReceiverButton.enabled = running;
    self.receiverStateLabel.stringValue = running ? NSLocalizedString(@"Receiving is available", nil) :
        (self.receiverPaused ? NSLocalizedString(@"Receiving is paused", nil) : NSLocalizedString(@"Receiver is not running", nil));
    if (self.receiverCodeLabel.window) {
        NSMutableOrderedSet<NSString *> *codes = [NSMutableOrderedSet orderedSet];
        if (running) {
            for (NSString *host in [self localIPv4Addresses])
                [codes addObject:[@"#" stringByAppendingString:[host componentsSeparatedByString:@"."].lastObject]];
        }
        self.receiverCodeLabel.stringValue = [codes.array componentsJoinedByString:@"   "];
        self.receiverCodeLabel.hidden = !codes.count;
    }
}

- (void)storeFavorite:(LSDevice *)device {
    [self storeFavorite:device paired:NO];
}

- (void)storeFavorite:(LSDevice *)device paired:(BOOL)paired {
    [self storeFavorite:device paired:paired publicKey:nil];
}

- (void)storeFavorite:(LSDevice *)device paired:(BOOL)paired publicKey:(NSString *)publicKey {
    if (!device.fingerprint.length) return;
    NSMutableArray *favorites = [self.settingsStore.favorites mutableCopy];
    NSUInteger index = [favorites indexOfObjectPassingTest:^BOOL(NSDictionary *item, NSUInteger i, BOOL *stop) {
        return [device.fingerprint caseInsensitiveCompare:item[@"fingerprint"] ?: @""] == NSOrderedSame;
    }];
    NSDictionary *existing = index == NSNotFound ? nil : favorites[index];
    BOOL customName = [existing[@"customAlias"] boolValue];
    NSMutableDictionary *record = [@{
        @"alias": customName ? existing[@"alias"] : device.alias, @"customAlias": @(customName),
        @"host": device.host, @"port": @(device.port), @"protocol": device.protocol,
        @"version": device.version ?: @"2.2",
        @"fingerprint": device.fingerprint, @"deviceModel": device.deviceModel, @"deviceType": device.deviceType,
        @"paired": @(paired || [existing[@"paired"] boolValue])
    } mutableCopy];
    NSMutableArray<NSMutableDictionary *> *channelRecords = [NSMutableArray array];
    for (NSDictionary *existingChannel in [existing[@"channels"] isKindOfClass:[NSArray class]] ? existing[@"channels"] : @[]) {
        if ([existingChannel isKindOfClass:[NSDictionary class]]) [channelRecords addObject:[existingChannel mutableCopy]];
    }
    for (LSDeviceChannel *channel in device.channels) {
        NSMutableDictionary *channelRecord = [channel.dictionaryRepresentation mutableCopy];
        NSUInteger index = [channelRecords indexOfObjectPassingTest:^BOOL(NSDictionary *candidate, NSUInteger candidateIndex, BOOL *stop) {
            return [candidate[@"host"] isEqualToString:channel.host] &&
                [candidate[@"port"] unsignedIntegerValue] == channel.port &&
                [[candidate[@"protocol"] lowercaseString] isEqualToString:channel.protocol];
        }];
        if (index == NSNotFound) {
            [channelRecords addObject:channelRecord];
        } else {
            NSMutableDictionary *previous = channelRecords[index];
            if (channel.outboundStatus == LSDeviceChannelOutboundStatusUntested && previous[@"outboundStatus"]) {
                channelRecord[@"outboundStatus"] = previous[@"outboundStatus"];
            }
            if (!channel.inboundDate && previous[@"inboundDate"]) channelRecord[@"inboundDate"] = previous[@"inboundDate"];
            channelRecords[index] = channelRecord;
        }
    }
    [channelRecords sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        NSInteger leftStatus = [left[@"outboundStatus"] integerValue];
        NSInteger rightStatus = [right[@"outboundStatus"] integerValue];
        NSInteger leftPriority = leftStatus == LSDeviceChannelOutboundStatusReachable ? 0 :
            (leftStatus == LSDeviceChannelOutboundStatusUntested ? 1 : 2);
        NSInteger rightPriority = rightStatus == LSDeviceChannelOutboundStatusReachable ? 0 :
            (rightStatus == LSDeviceChannelOutboundStatusUntested ? 1 : 2);
        if (leftPriority != rightPriority) return leftPriority < rightPriority ? NSOrderedAscending : NSOrderedDescending;
        BOOL leftSecure = [left[@"protocol"] isEqualToString:@"https"];
        BOOL rightSecure = [right[@"protocol"] isEqualToString:@"https"];
        if (leftSecure != rightSecure) return leftSecure ? NSOrderedAscending : NSOrderedDescending;
        NSDate *leftSeen = [left[@"lastSeen"] isKindOfClass:[NSDate class]] ? left[@"lastSeen"] : [NSDate distantPast];
        NSDate *rightSeen = [right[@"lastSeen"] isKindOfClass:[NSDate class]] ? right[@"lastSeen"] : [NSDate distantPast];
        NSComparisonResult seenResult = [rightSeen compare:leftSeen];
        if (seenResult != NSOrderedSame) return seenResult;
        return [left[@"host"] localizedStandardCompare:right[@"host"]];
    }];
    record[@"channels"] = channelRecords;
    if (channelRecords.count > 0) {
        NSDictionary *preferred = channelRecords.firstObject;
        record[@"host"] = preferred[@"host"];
        record[@"port"] = preferred[@"port"];
        record[@"protocol"] = preferred[@"protocol"];
    }
    record[@"publicKey"] = publicKey ?: existing[@"publicKey"];
    if (index == NSNotFound) [favorites addObject:record];
    else if ([record isEqualToDictionary:existing]) return;
    else favorites[index] = record;
    self.settingsStore.favorites = favorites;
    [self.webRTC updateTrustedDevices];
    [self.favoritesTableView reloadData];
}

- (void)favoriteSelectedDevice:(id)sender {
    NSInteger row = self.deviceTableView.clickedRow;
    LSDevice *device = row >= 0 && row < (NSInteger)self.devices.count ? self.devices[(NSUInteger)row] : [self selectedDevice];
    if (device && ![device.fingerprint hasPrefix:@"webrtc-session:"]) [self storeFavorite:device];
}

- (void)toggleFavoriteFromCell:(NSButton *)button {
    LSDevice *device = nil;
    for (LSDevice *candidate in self.devices) {
        if ([candidate.fingerprint caseInsensitiveCompare:button.identifier] == NSOrderedSame) {
            device = candidate;
            break;
        }
    }
    if (!device) return;
    NSUInteger index = [self.settingsStore.favorites indexOfObjectPassingTest:^BOOL(NSDictionary *item, NSUInteger row, BOOL *stop) {
        return [item[@"fingerprint"] caseInsensitiveCompare:button.identifier] == NSOrderedSame;
    }];
    if (index == NSNotFound) [self storeFavorite:device];
    else [self removeFavoriteWithFingerprint:button.identifier];
    [self.deviceTableView reloadData];
}

- (void)copySelectedFavoriteAddress:(id)sender {
    NSInteger row = self.favoritesTableView.selectedRow;
    if (row < 0 || row >= (NSInteger)self.settingsStore.favorites.count) { NSBeep(); return; }
    NSDictionary *favorite = self.settingsStore.favorites[(NSUInteger)row];
    if ([favorite[@"protocol"] isEqualToString:@"webrtc"]) { NSBeep(); return; }
    NSArray *channels = [favorite[@"channels"] isKindOfClass:[NSArray class]] ? favorite[@"channels"] : @[];
    NSMutableArray *addresses = [NSMutableArray array];
    for (NSDictionary *channel in channels) {
        [addresses addObject:LSFormattedEndpoint(channel[@"host"] ?: @"", [channel[@"port"] unsignedIntegerValue])];
    }
    if (!addresses.count && [favorite[@"host"] isKindOfClass:[NSString class]])
        [addresses addObject:LSFormattedEndpoint(favorite[@"host"], [favorite[@"port"] unsignedIntegerValue])];
    if (!addresses.count) { NSBeep(); return; }
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:[addresses componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
}

- (void)editFavorite:(id)sender {
    NSInteger row = self.favoritesTableView.selectedRow;
    if (row < 0 || row >= (NSInteger)self.settingsStore.favorites.count) return;
    NSDictionary *favorite = self.settingsStore.favorites[(NSUInteger)row];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Edit Favorite", nil);
    alert.informativeText = favorite[@"fingerprint"];
    NSStackView *fields = [[NSStackView alloc] initWithFrame:NSMakeRect(0, 0, 380, 58)];
    fields.orientation = NSUserInterfaceLayoutOrientationVertical;
    fields.alignment = NSLayoutAttributeLeading;
    NSTextField *name = [[NSTextField alloc] initWithFrame:NSZeroRect];
    name.stringValue = favorite[@"alias"];
    [name.widthAnchor constraintEqualToConstant:350].active = YES;
    [fields addArrangedSubview:name];
    NSButton *paired = LSCheckbox(NSLocalizedString(@"Trust this device for automatic receipt", nil), nil, NULL, [favorite[@"paired"] boolValue]);
    paired.enabled = [favorite[@"protocol"] isEqualToString:@"https"] || [favorite[@"publicKey"] length] > 0;
    [fields addArrangedSubview:paired];
    alert.accessoryView = fields;
    [alert addButtonWithTitle:NSLocalizedString(@"Save", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSMutableArray *records = [self.settingsStore.favorites mutableCopy];
        NSUInteger index = [records indexOfObjectPassingTest:^BOOL(NSDictionary *item, NSUInteger i, BOOL *stop) {
            return [item[@"fingerprint"] isEqualToString:favorite[@"fingerprint"]];
        }];
        if (index == NSNotFound) return;
        NSMutableDictionary *record = [records[index] mutableCopy];
        NSString *trimmed = [name.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length && ![trimmed isEqualToString:record[@"alias"]]) {
            record[@"alias"] = trimmed;
            record[@"customAlias"] = @YES;
        }
        record[@"paired"] = @(paired.enabled && paired.state == NSOnState);
        records[index] = record;
        self.settingsStore.favorites = records;
        [self.webRTC updateTrustedDevices];
        [self.favoritesTableView reloadData];
    }];
}

- (void)removeFavorite:(id)sender {
    NSInteger row = self.favoritesTableView.selectedRow; if (row < 0 || row >= (NSInteger)self.settingsStore.favorites.count) return;
    NSMutableArray *favorites = [self.settingsStore.favorites mutableCopy]; [favorites removeObjectAtIndex:(NSUInteger)row]; self.settingsStore.favorites = favorites; [self buildFavoritesPage];
    [self.webRTC updateTrustedDevices];
}

- (void)httpServer:(LSHTTPServer *)server didRegisterDevice:(NSDictionary *)info atHost:(NSString *)host {
    if (!host.length || ![info[@"alias"] isKindOfClass:[NSString class]] ||
        ![info[@"version"] isKindOfClass:[NSString class]] ||
        (![info[@"version"] hasPrefix:@"2."] && ![info[@"version"] isEqualToString:@"1.0"])) return;
    [self.discoveryService rememberRegisteredDevice:info atHost:host];
    [self.discoveryService recordInboundConnectionFromDevice:[[LSDevice alloc] initWithAnnouncement:info host:host]];
    if (!self.settingsStore.usesHTTPS) return;
    LSDevice *device = [[LSDevice alloc] initWithAnnouncement:info host:host];
    for (NSDictionary *favorite in self.settingsStore.favorites) {
        if ([favorite[@"protocol"] isEqualToString:@"https"] &&
            [device.fingerprint caseInsensitiveCompare:favorite[@"fingerprint"] ?: @""] == NSOrderedSame) {
            [self storeFavorite:device];
            break;
        }
    }
}

- (void)clearHistory:(id)sender {
    NSAlert *alert = [[NSAlert alloc] init]; alert.messageText = NSLocalizedString(@"Clear Transfer History?", nil); alert.informativeText = NSLocalizedString(@"Saved files will remain in the destination folder.", nil); [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Clear History", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) { if (response == NSAlertSecondButtonReturn) { self.settingsStore.history = @[]; [self buildHistoryPage]; } }];
}

- (void)removeHistoryEntry:(id)sender {
    NSInteger row = [self historyRowForSender:sender];
    if (row < 0 || row >= (NSInteger)self.settingsStore.history.count) return;
    NSMutableArray *history = [self.settingsStore.history mutableCopy];
    [history removeObjectAtIndex:(NSUInteger)row];
    self.settingsStore.history = history;
    [self buildHistoryPage];
}
- (void)clearDiagnostics:(id)sender { [self.diagnostics removeAllObjects]; [self buildDiagnosticsPage]; }

- (NSInteger)historyRowForSender:(id)sender {
    NSInteger row = [sender isKindOfClass:[NSMenuItem class]] ? self.historyTableView.clickedRow : self.historyTableView.selectedRow;
    return row >= 0 && row < (NSInteger)self.settingsStore.history.count ? row : -1;
}

- (void)showMissingHistoryItem {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"The item may have been moved or deleted.", nil);
    [alert addButtonWithTitle:NSLocalizedString(@"OK", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)openReceiveFolder:(id)sender {
    NSString *path = self.settingsStore.destination;
    if (!path.length || ![[NSWorkspace sharedWorkspace] openFile:path]) [self showMissingHistoryItem];
}

- (void)revealHistoryItem:(id)sender {
    NSInteger row = [self historyRowForSender:sender];
    if (row < 0) return;
    NSString *path = self.settingsStore.history[(NSUInteger)row][@"path"];
    if (path.length && [[NSFileManager defaultManager] fileExistsAtPath:path])
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
    else if (path.length) [self showMissingHistoryItem];
    else NSBeep();
}

- (void)openHistoryItem:(id)sender {
    NSInteger row = [self historyRowForSender:sender];
    if (row < 0) return;
    NSDictionary *item = self.settingsStore.history[(NSUInteger)row];
    NSString *message = item[@"message"];
    if ([message isKindOfClass:[NSString class]]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = NSLocalizedString(@"Message", nil);
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 420, 150)];
        scroll.hasVerticalScroller = YES;
        scroll.borderType = NSBezelBorder;
        NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
        text.autoresizingMask = NSViewWidthSizable;
        text.textContainer.widthTracksTextView = YES;
        text.editable = NO;
        text.string = message;
        scroll.documentView = text;
        alert.accessoryView = scroll;
        [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
        [alert addButtonWithTitle:NSLocalizedString(@"Copy Message", nil)];
        [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
            if (response != NSAlertSecondButtonReturn) return;
            NSPasteboard *board = [NSPasteboard generalPasteboard];
            [board clearContents];
            [board setString:message forType:NSPasteboardTypeString];
        }];
        return;
    }
    NSString *path = item[@"path"];
    if (!path.length || ![[NSFileManager defaultManager] fileExistsAtPath:path] || ![[NSWorkspace sharedWorkspace] openFile:path])
        [self showMissingHistoryItem];
}

- (void)showMyQRCode:(id)sender {
    [self.receiveDetailsPopover close];
    NSString *host = [self localIPv4Addresses].firstObject ?: @"127.0.0.1";
    [self showQRCodeForString:[NSString stringWithFormat:@"%@://%@:%lu", self.settingsStore.encryptionEnabled ? @"https" : @"http", host, (unsigned long)self.settingsStore.port] title:NSLocalizedString(@"LocalSend EC Address", nil)];
}
- (void)showQRCodeForString:(NSString *)value title:(NSString *)title {
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"]; [filter setValue:[value dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"]; [filter setValue:@"Q" forKey:@"inputCorrectionLevel"];
    CIImage *ciImage = filter.outputImage; if (!ciImage) return; CGImageRef cg = [[CIContext contextWithOptions:nil] createCGImage:ciImage fromRect:ciImage.extent]; NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg]; NSImage *image = [[NSImage alloc] initWithSize:rep.size]; [image addRepresentation:rep]; CGImageRelease(cg);
    NSImageView *view = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 220, 220)]; view.image = image; NSAlert *alert = [[NSAlert alloc] init]; alert.messageText = title; alert.informativeText = value; alert.accessoryView = view; [alert addButtonWithTitle:NSLocalizedString(@"Copy Address", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) { if (response == NSAlertFirstButtonReturn) { NSPasteboard *board = [NSPasteboard generalPasteboard]; [board clearContents]; [board setString:value forType:NSPasteboardTypeString]; } }];
}

- (void)enableWebDownload:(id)sender { if (!self.pendingFileURLs.count) { self.shareFilesAfterSelection = YES; [self chooseFiles:sender]; return; } [self.httpServer setSharedFiles:self.pendingFileURLs]; self.settingsStore.webMode = @"download"; [self restartNetworkServices]; [self showWebLink]; }
- (void)enableWebReceive:(id)sender { self.settingsStore.webMode = @"upload"; [self restartNetworkServices]; [self showWebLink]; }
- (void)disableWebShare:(id)sender { self.settingsStore.webMode = @"disabled"; [self restartNetworkServices]; }
- (void)showWebLink {
    NSString *host = [self localIPv4Addresses].firstObject ?: @"127.0.0.1";
    NSString *url = [NSString stringWithFormat:@"%@://%@:%lu", self.settingsStore.usesWebHTTPS ? @"https" : @"http", host, (unsigned long)self.settingsStore.webPort];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Browser Link Ready", nil);
    alert.informativeText = url;
    [alert addButtonWithTitle:NSLocalizedString(@"Copy Link", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Show QR Code", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Open in Browser", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)].keyEquivalent = @"\033";
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) {
            NSPasteboard *board = [NSPasteboard generalPasteboard];
            [board clearContents];
            [board setString:url forType:NSPasteboardTypeString];
        } else if (response == NSAlertSecondButtonReturn) {
            [self showQRCodeForString:url title:NSLocalizedString(@"Browser Link", nil)];
        } else if (response == NSAlertThirdButtonReturn) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
        }
    }];
}

- (void)showNetworkInterfaces:(id)sender {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Network Interfaces", nil);
    alert.informativeText = NSLocalizedString(@"Enter interface names or IP address patterns, one per line. Use * to match part of an address.", nil);
    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 440, 210)];
    NSPopUpButton *mode = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 182, 440, 24) pullsDown:NO];
    [mode addItemsWithTitles:@[NSLocalizedString(@"All interfaces", nil), NSLocalizedString(@"Allow matching interfaces", nil),
                               NSLocalizedString(@"Block matching interfaces", nil)]];
    NSArray *modes = @[@"all", @"allow", @"block"];
    NSUInteger index = [modes indexOfObject:self.settingsStore.interfaceFilterMode];
    [mode selectItemAtIndex:index == NSNotFound ? 0 : (NSInteger)index];
    mode.toolTip = NSLocalizedString(@"Choose which active network interfaces LocalSend may use. Use * as an address pattern wildcard.", nil);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 82, 440, 90)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTextView *filters = [[NSTextView alloc] initWithFrame:scroll.bounds];
    filters.richText = NO;
    filters.string = [self.settingsStore.interfaceFilters componentsJoinedByString:@"\n"];
    filters.toolTip = NSLocalizedString(@"Interface names or address patterns, one per line. Use * to match any sequence.", nil);
    scroll.documentView = filters;
    [scroll.widthAnchor constraintEqualToConstant:440].active = YES;
    [scroll.heightAnchor constraintEqualToConstant:105].active = YES;
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *interface in [self.settingsStore activeNetworkInterfaces]) {
        NSArray *addresses = interface[@"addresses"];
        NSString *state = [self.settingsStore allowsInterfaceNamed:interface[@"name"] addresses:addresses]
            ? NSLocalizedString(@"Allowed", nil) : NSLocalizedString(@"Blocked", nil);
        [lines addObject:[NSString stringWithFormat:@"%@ · %@ · %@", interface[@"name"], state, [addresses componentsJoinedByString:@", "]]];
    }
    NSScrollView *preview = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 440, 72)];
    preview.hasVerticalScroller = YES;
    preview.borderType = NSBezelBorder;
    NSTextView *interfaceList = [[NSTextView alloc] initWithFrame:preview.bounds];
    interfaceList.editable = NO;
    interfaceList.string = [lines componentsJoinedByString:@"\n"];
    preview.documentView = interfaceList;
    for (NSView *view in @[mode, scroll, preview]) [accessory addSubview:view];
    alert.accessoryView = accessory;
    [alert addButtonWithTitle:NSLocalizedString(@"Apply", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSMutableOrderedSet *rules = [NSMutableOrderedSet orderedSet];
        for (NSString *line in [filters.string componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *rule = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (rule.length) [rules addObject:rule];
        }
        self.settingsStore.interfaceFilters = rules.array;
        self.settingsStore.interfaceFilterMode = modes[(NSUInteger)MAX(0, mode.indexOfSelectedItem)];
        [self restartNetworkServices];
    }];
}

- (void)regenerateAlias:(id)sender {
    NSArray *adjectives = @[@"Bright", @"Quick", @"Calm", @"Bold", @"Happy", @"Swift", @"Clever", @"Sunny"];
    NSArray *nouns = @[@"Falcon", @"Cedar", @"Comet", @"Otter", @"Maple", @"River", @"Robin", @"Tiger"];
    self.settingsDeviceName.stringValue = [NSString stringWithFormat:@"%@ %@",
        adjectives[arc4random_uniform((uint32_t)adjectives.count)], nouns[arc4random_uniform((uint32_t)nouns.count)]];
    [self saveSettingsField:self.settingsDeviceName];
}

- (NSString *)validationMessageForField:(NSTextField *)field value:(NSString *)value {
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (field == self.settingsDeviceName && !trimmed.length) return NSLocalizedString(@"Enter a device name.", nil);
    if (field == self.settingsPort || field == self.settingsWebPort) {
        NSUInteger port = 0;
        if (![self parsePort:trimmed result:&port]) return NSLocalizedString(@"Enter a valid port from 1 to 65535.", nil);
        NSUInteger otherPort = field == self.settingsPort ? self.settingsStore.webPort : self.settingsStore.port;
        if (port == otherPort && ![self.settingsStore.webMode isEqualToString:@"disabled"])
            return NSLocalizedString(@"Enter different valid app and browser ports, from 1 to 65535.", nil);
    } else if (field == self.settingsDiscoveryTimeout) {
        NSUInteger timeout = 0;
        if (![self parsePort:trimmed result:&timeout] || timeout < 100 || timeout > 10000)
            return NSLocalizedString(@"Enter a discovery timeout from 100 to 10000 milliseconds.", nil);
    } else if (field == self.settingsMulticastGroup) {
        struct in_addr address;
        if (inet_pton(AF_INET, trimmed.UTF8String, &address) != 1 || !IN_MULTICAST(ntohl(address.s_addr)))
            return NSLocalizedString(@"Enter an IPv4 multicast address.", nil);
    }
    return nil;
}

- (void)showSettingsStatus:(NSString *)message {
    if (![self.currentSection isEqualToString:@"Settings"]) return;
    self.statusLabel.stringValue = message ?: @"";
    self.statusLabel.toolTip = message;
}

- (void)controlTextDidChange:(NSNotification *)notification {
    NSTextField *field = notification.object;
    NSTextView *editor = notification.userInfo[@"NSFieldEditor"];
    if (!editor) editor = (NSTextView *)field.currentEditor;
    if (!editor || editor.hasMarkedText) return;
    [self showSettingsStatus:[self validationMessageForField:field value:editor.string]];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    [self saveSettingsField:notification.object];
}

- (void)saveSettingsField:(NSTextField *)field {
    LSSettingsStore *settings = self.settingsStore;
    NSString *value = field.stringValue;
    NSString *message = [self validationMessageForField:field value:value];
    if (message) {
        if (field == self.settingsDeviceName) field.stringValue = settings.deviceName;
        else if (field == self.settingsPort) field.stringValue = [@(settings.port) stringValue];
        else if (field == self.settingsWebPort) field.stringValue = [@(settings.webPort) stringValue];
        else if (field == self.settingsDiscoveryTimeout) field.stringValue = [@(settings.discoveryTimeout) stringValue];
        else if (field == self.settingsMulticastGroup) field.stringValue = settings.multicastGroup;
        [self showSettingsStatus:message];
        return;
    }

    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL changed = NO;
    BOOL receiver = NO;
    BOOL webRTC = NO;
    if (field == self.settingsDeviceName) {
        changed = ![settings.deviceName isEqualToString:trimmed];
        if (changed) {
            settings.deviceName = trimmed;
            [self.httpServer updateDeviceName:trimmed];
            [self.discoveryService updateDeviceName:trimmed];
            webRTC = YES;
        }
        field.stringValue = trimmed;
    } else if (field == self.settingsDeviceModel) {
        changed = ![settings.deviceModel isEqualToString:trimmed];
        if (changed) {
            settings.deviceModel = trimmed;
            [self.discoveryService announce];
            webRTC = YES;
        }
        field.stringValue = trimmed;
    } else if (field == self.settingsPort) {
        changed = settings.port != (NSUInteger)trimmed.integerValue;
        if (changed) settings.port = (NSUInteger)trimmed.integerValue;
        receiver = YES;
    } else if (field == self.settingsWebPort) {
        changed = settings.webPort != (NSUInteger)trimmed.integerValue;
        if (changed) settings.webPort = (NSUInteger)trimmed.integerValue;
        receiver = ![settings.webMode isEqualToString:@"disabled"];
    } else if (field == self.settingsDiscoveryTimeout) {
        changed = settings.discoveryTimeout != (NSUInteger)trimmed.integerValue;
        if (changed) settings.discoveryTimeout = (NSUInteger)trimmed.integerValue;
        webRTC = YES;
    } else if (field == self.settingsMulticastGroup) {
        changed = ![settings.multicastGroup isEqualToString:trimmed];
        if (changed) settings.multicastGroup = trimmed;
        field.stringValue = trimmed;
        receiver = YES;
    } else if (field == self.settingsReceivePIN) {
        changed = ![(settings.receivePIN ?: @"") isEqualToString:value];
        if (changed) settings.receivePIN = value.length ? value : nil;
        webRTC = YES;
    } else if (field == self.settingsSendPIN) {
        changed = ![(settings.sendPIN ?: @"") isEqualToString:value];
        if (changed) settings.sendPIN = value.length ? value : nil;
    } else if (field == self.settingsWebPIN) {
        changed = ![(settings.webPIN ?: @"") isEqualToString:value];
        if (changed) settings.webPIN = value.length ? value : nil;
    } else if (field == self.signalingField) {
        changed = ![settings.signalingServer isEqualToString:trimmed];
        if (changed) settings.signalingServer = trimmed;
        field.stringValue = trimmed;
        webRTC = YES;
    } else if (field == self.stunField) {
        changed = ![settings.stunServer isEqualToString:trimmed];
        if (changed) settings.stunServer = trimmed;
        field.stringValue = trimmed;
        webRTC = YES;
    }
    if (changed) [self settingsDidChangeReceiver:receiver webRTC:webRTC];
}

- (void)settingsPopupChanged:(NSPopUpButton *)popup {
    if (popup.indexOfSelectedItem < 0) return;
    if (popup == self.settingsSendModePopup) {
        self.settingsStore.sendMode = popup.indexOfSelectedItem == 1;
    } else if (popup == self.settingsDeviceTypePopup) {
        self.settingsStore.deviceType = @[@"desktop", @"mobile", @"web", @"headless", @"server"][popup.indexOfSelectedItem];
        [self.discoveryService announce];
        [self settingsDidChangeReceiver:NO webRTC:YES];
    } else if (popup == self.settingsWebMode) {
        NSString *mode = @[@"disabled", @"download", @"upload"][popup.indexOfSelectedItem];
        if (![mode isEqualToString:@"disabled"] && self.settingsStore.port == self.settingsStore.webPort) {
            [popup selectItemAtIndex:[@[@"disabled", @"download", @"upload"] indexOfObject:self.settingsStore.webMode]];
            [self showSettingsStatus:NSLocalizedString(@"Enter different valid app and browser ports, from 1 to 65535.", nil)];
            return;
        }
        if (![mode isEqualToString:self.settingsStore.webMode]) {
            if ([mode isEqualToString:@"download"]) [self.httpServer setSharedFiles:self.pendingFileURLs];
            self.settingsStore.webMode = mode;
            [self settingsDidChangeReceiver:YES webRTC:NO];
        }
    }
}

- (void)settingsDidChangeReceiver:(BOOL)receiver webRTC:(BOOL)webRTC {
    self.needsReceiverRestart |= receiver;
    self.needsWebRTCRestart |= webRTC && self.settingsStore.webRTCEnabled;
    [self showSettingsStatus:nil];
    [self applyPendingServiceChanges];
}

- (void)applyPendingServiceChanges {
    if (!self.needsReceiverRestart && !self.needsWebRTCRestart) return;
    if (self.sending || self.incomingTransfers.count || self.webRTCReceiveID || self.window.attachedSheet) {
        [self showSettingsStatus:NSLocalizedString(@"Network changes take effect after the current transfer.", nil)];
        return;
    }
    BOOL restartReceiver = self.needsReceiverRestart;
    BOOL restartWebRTC = self.needsWebRTCRestart;
    self.needsReceiverRestart = NO;
    self.needsWebRTCRestart = NO;
    if (restartReceiver) [self restartNetworkServices];
    if (restartWebRTC) {
        [self.webRTC stop];
        [self.webRTC start];
    }
    [self showSettingsStatus:nil];
}


- (void)settingChanged:(NSButton *)button {
    if (button == self.quickSaveCheckbox) {
        self.settingsStore.quickSave = button.state == NSOnState;
        if (self.settingsStore.quickSave) {
            self.settingsStore.quickSaveFromFavorites = NO;
            self.quickSaveFavoritesCheckbox.state = NSOffState;
        }
    }
    if (button == self.quickSaveFavoritesCheckbox) {
        self.settingsStore.quickSaveFromFavorites = button.state == NSOnState;
        if (self.settingsStore.quickSaveFromFavorites) {
            self.settingsStore.quickSave = NO;
            self.quickSaveCheckbox.state = NSOffState;
        }
    }
    if (button == self.saveHistoryCheckbox) self.settingsStore.saveHistory = button.state == NSOnState;
    if (button == self.verifyChecksumCheckbox) self.settingsStore.verifyChecksums = button.state == NSOnState;
    if (button == self.createChecksumCheckbox) self.settingsStore.createChecksums = button.state == NSOnState;
    if (button == self.autoFinishCheckbox) self.settingsStore.autoFinish = button.state == NSOnState;
    if (button == self.encryptionCheckbox) {
        self.settingsStore.encryptionEnabled = button.state == NSOnState;
        [self settingsDidChangeReceiver:YES webRTC:NO];
    }
    if (button == self.webEncryptionCheckbox) {
        self.settingsStore.webEncryptionEnabled = button.state == NSOnState;
        [self settingsDidChangeReceiver:![self.settingsStore.webMode isEqualToString:@"disabled"] webRTC:NO];
    }
    if (button == self.webRTCCheckbox) {
        self.settingsStore.webRTCEnabled = button.state == NSOnState;
        [self updateWebRTCFields:button];
        self.needsWebRTCRestart = YES;
        [self applyPendingServiceChanges];
    }
    if (button == self.alwaysOnTopCheckbox) {
        self.settingsStore.alwaysOnTop = button.state == NSOnState;
        self.window.level = self.settingsStore.alwaysOnTop ? NSFloatingWindowLevel : NSNormalWindowLevel;
    }
    if (button == self.minimizeCheckbox) self.settingsStore.minimizeToDock = button.state == NSOnState;
    if (button == self.saveWindowPlacementCheckbox) self.settingsStore.saveWindowPlacement = button.state == NSOnState;
    if (button == self.shareLinkAutoAcceptCheckbox) self.settingsStore.shareViaLinkAutoAccept = button.state == NSOnState;
    if (button == self.receiveLinkAutoAcceptCheckbox) self.settingsStore.receiveViaLinkAutoAccept = button.state == NSOnState;
}

- (void)changeLanguage:(NSPopUpButton *)popup {
    NSString *language = popup.selectedItem.representedObject;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (language.length) {
        [defaults setObject:language forKey:@"LocalSendLanguage"];
        [defaults setObject:@[language] forKey:@"AppleLanguages"];
    } else {
        [defaults removeObjectForKey:@"LocalSendLanguage"];
        [defaults removeObjectForKey:@"AppleLanguages"];
    }
    self.settingsLanguageStatus.stringValue = NSLocalizedString(@"Reopen LocalSend EC to apply the language change.", nil);
    self.settingsLanguageStatus.superview.hidden = NO;
    [self.settingsLanguageStatus scrollRectToVisible:self.settingsLanguageStatus.bounds];
}
- (void)accentChanged:(NSPopUpButton *)popup {
    self.settingsStore.accentName = @[@"Teal", @"Indigo", @"Graphite", @"Coral"][MAX(0, popup.indexOfSelectedItem)];
    [self applyAccent];
}

- (void)applyAccent {
    NSDictionary *colors = @{
        @"Teal": [NSColor colorWithCalibratedRed:0.06 green:0.42 blue:0.45 alpha:1],
        @"Indigo": [NSColor colorWithCalibratedRed:0.26 green:0.32 blue:0.61 alpha:1],
        @"Graphite": [NSColor colorWithCalibratedWhite:0.33 alpha:1],
        @"Coral": [NSColor colorWithCalibratedRed:0.66 green:0.27 blue:0.24 alpha:1]
    };
    NSColor *accent = colors[self.settingsStore.accentName] ?: colors[@"Teal"];
    self.titleLabel.textColor = accent;
    self.receiverNameLabel.textColor = accent;
}
- (void)chooseDestination:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.directoryURL = [NSURL fileURLWithPath:self.settingsStore.destination isDirectory:YES];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSInteger result) {
        if (result == NSModalResponseOK && panel.URL) {
            self.settingsStore.destination = panel.URL.path;
            [self updateSettingsDestination];
        }
    }];
}

- (void)discoveryService:(LSDiscoveryService *)service didUpdateDevices:(NSArray<LSDevice *> *)devices {
    self.lanDevices = devices;
    [self updateNearbyDevices];
}

- (LSDevice *)deviceWithReachableChannel:(LSDevice *)device {
    for (LSDeviceChannel *channel in device.channels) {
        if (channel.outboundStatus == LSDeviceChannelOutboundStatusReachable)
            return channel == device.channels.firstObject ? device : [device deviceUsingChannel:channel];
    }
    return nil;
}

- (void)updateNearbyDevices {
    NSMutableDictionary *combined = [NSMutableDictionary dictionary];
    for (LSDevice *device in self.lanDevices) {
        LSDevice *reachable = [self deviceWithReachableChannel:device];
        if (reachable) combined[reachable.fingerprint.uppercaseString] = reachable;
    }
    for (LSDevice *device in self.webRTCPeers.allValues) {
        if (!combined[device.fingerprint.uppercaseString]) combined[device.fingerprint.uppercaseString] = device;
    }
    NSArray<LSDevice *> *devices = [combined.allValues sortedArrayUsingComparator:^NSComparisonResult(LSDevice *first, LSDevice *second) {
        return [first.alias localizedStandardCompare:second.alias];
    }];
    NSMutableSet *selection = [NSMutableSet set];
    for (LSDevice *device in [self selectedDevices]) [selection addObject:device.fingerprint.uppercaseString];
    if (self.pendingDeviceSelection && combined[self.pendingDeviceSelection]) {
        if ([self.currentSection isEqualToString:@"Send"]) {
            if (!self.settingsStore.sendMode) [selection removeAllObjects];
            [selection addObject:self.pendingDeviceSelection];
        }
        self.pendingDeviceSelection = nil;
    }
    self.devices = devices;
    [self.deviceTableView reloadData];
    self.emptyDevicesLabel.hidden = devices.count != 0;
    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
    for (NSUInteger index = 0; index < devices.count; index++) {
        if ([selection containsObject:devices[index].fingerprint.uppercaseString]) [indexes addIndex:index];
    }
    if (indexes.count) [self.deviceTableView selectRowIndexes:indexes byExtendingSelection:NO];
    else [self.deviceTableView deselectAll:self];
    if ([self.currentSection isEqualToString:@"Send"] && !self.probing) self.statusLabel.stringValue = [self deviceCountStatus];
    [self updateSendButton];
}

- (void)selectConnectedDevice:(LSDevice *)device {
    [self showSectionNamed:@"Send"];
    self.pendingDeviceSelection = device.fingerprint.uppercaseString;
    [self updateNearbyDevices];
}

- (void)handleWebRTCEvent:(NSDictionary *)event {
    NSString *kind = event[@"event"];
    NSString *sessionID = event[@"sessionId"];
    for (LSTransfer *transfer in self.outgoingTransfers) [transfer.client handleWebRTCEvent:event];
    if ([kind isEqualToString:@"connected"]) {
        [self.webRTCPeers removeAllObjects];
        for (NSDictionary *peer in event[@"peers"]) [self rememberWebRTCPeer:peer];
        [self updateNearbyDevices];
    } else if ([kind isEqualToString:@"peer"]) {
        [self rememberWebRTCPeer:event[@"peer"]];
        [self updateNearbyDevices];
    } else if ([kind isEqualToString:@"left"]) {
        [self.webRTCPeers removeObjectForKey:event[@"peerId"]];
        [self updateNearbyDevices];
    } else if ([kind isEqualToString:@"disconnected"]) {
        [self.webRTCPeers removeAllObjects];
        [self updateNearbyDevices];
        for (LSTransfer *transfer in self.outgoingTransfers) {
            if (!transfer.finished && [transfer.device.protocol isEqualToString:@"webrtc"]) {
                [transfer.client webRTCDisconnected];
            }
        }
        if (self.webRTCReceiveID) [self finishWebRTCReceiveWithError:NSLocalizedString(@"WebRTC disconnected.", nil)];
    } else if ([kind isEqualToString:@"error"]) {
        [self addDiagnostic:event[@"error"]];
    } else if ([kind isEqualToString:@"pin_required"]) {
        [self requestWebRTCPIN:sessionID];
    } else if ([kind isEqualToString:@"pair_request"]) {
        [self confirmWebRTCPair:event];
    } else if ([kind isEqualToString:@"paired"]) {
        LSDevice *device = [self rememberWebRTCPeer:event[@"peer"]];
        if (device) [self storeFavorite:device paired:YES publicKey:event[@"publicKey"]];
        [self updateNearbyDevices];
    } else if ([kind isEqualToString:@"pair_declined"]) {
        [self addDiagnostic:NSLocalizedString(@"The other device declined pairing.", nil)];
    } else if ([kind isEqualToString:@"offer"]) {
        [self confirmWebRTCOffer:event];
    } else if ([sessionID isEqualToString:self.webRTCReceiveID]) {
        LSTransfer *transfer = self.incomingTransfers[sessionID];
        if ([kind isEqualToString:@"progress"]) {
            NSString *fileID = event[@"fileId"];
            if (fileID.length) transfer.fileBytes[fileID] = event[@"fileBytes"];
            transfer.completedFiles = [event[@"completed"] unsignedIntegerValue];
            transfer.bytes = [event[@"bytes"] unsignedLongLongValue];
            [self updateTransferDisplay];
        } else if ([kind isEqualToString:@"saved_file"]) {
            NSURL *url = [NSURL fileURLWithPath:event[@"path"]];
            NSString *fileID = event[@"file"][@"id"];
            if (fileID.length) [transfer.completedIDs addObject:fileID];
            [self httpServer:self.httpServer didSaveFileAtURL:url fileInfo:event[@"file"] fromSender:self.webRTCReceiveSender];
        } else if ([kind isEqualToString:@"finished"]) {
            NSString *message = event[@"error"];
            if ([event[@"status"] isEqual:@"declined"]) message = NSLocalizedString(@"Rejected", nil);
            if ([event[@"status"] isEqual:@"cancelled"]) message = NSLocalizedString(@"Receive cancelled", nil);
            [self finishWebRTCReceiveWithError:message];
        }
    }
}

- (LSDevice *)rememberWebRTCPeer:(NSDictionary *)peer {
    if (![peer[@"id"] isKindOfClass:[NSString class]] || ![peer[@"alias"] isKindOfClass:[NSString class]]) return nil;
    NSMutableDictionary *details = [peer mutableCopy];
    details[@"protocol"] = @"webrtc";
    if (![details[@"fingerprint"] length]) details[@"fingerprint"] = [@"webrtc-session:" stringByAppendingString:peer[@"id"]];
    details[@"port"] = @0;
    self.webRTCPeers[peer[@"id"]] = [[LSDevice alloc] initWithAnnouncement:details host:peer[@"id"]];
    return self.webRTCPeers[peer[@"id"]];
}

- (void)confirmWebRTCPair:(NSDictionary *)event {
    NSString *sessionID = event[@"sessionId"];
    void (^reply)(BOOL) = ^(BOOL pair) {
        [self.webRTC sendCommand:@{@"action": @"pair", @"sessionId": sessionID, @"pair": @(pair)}];
    };
    if (self.window.attachedSheet) { reply(NO); return; }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Pair with %@?", nil), event[@"peer"][@"alias"] ?: NSLocalizedString(@"LocalSend device", nil)];
    alert.informativeText = [event[@"fingerprint"] stringByReplacingOccurrencesOfString:@"webrtc:" withString:@""];
    [alert addButtonWithTitle:NSLocalizedString(@"Pair", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Decline", nil)].keyEquivalent = @"\033";
    [self showMainWindow:self];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        reply(response == NSAlertFirstButtonReturn);
    }];
}

- (void)requestWebRTCPIN:(NSString *)sessionID {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Enter PIN", nil);
    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    alert.accessoryView = field;
    [alert addButtonWithTitle:NSLocalizedString(@"Connect", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];
    [self showMainWindow:self];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        [self.webRTC sendCommand:response == NSAlertFirstButtonReturn
            ? @{@"action": @"pin", @"sessionId": sessionID, @"pin": field.stringValue}
            : @{@"action": @"cancel", @"sessionId": sessionID}];
    }];
}

- (void)confirmWebRTCOffer:(NSDictionary *)offer {
    NSString *sessionID = offer[@"sessionId"];
    if (self.webRTCReceiveID || self.incomingTransfers.count || self.window.attachedSheet) {
        [self.webRTC sendCommand:@{@"action": @"cancel", @"sessionId": sessionID}];
        return;
    }
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    for (NSDictionary *file in offer[@"files"]) {
        if ([file[@"id"] isKindOfClass:[NSString class]] && [file[@"fileName"] isKindOfClass:[NSString class]]) files[file[@"id"]] = file;
    }
    self.webRTCReceiveID = sessionID;
    self.webRTCReceiveSender = offer[@"peer"];
    void (^accept)(NSSet *, NSString *, BOOL) = ^(NSSet *selected, NSString *destination, BOOL pair) {
        if (![self.webRTCReceiveID isEqualToString:sessionID]) return;
        NSMutableDictionary *paths = [NSMutableDictionary dictionary];
        NSMutableDictionary *accepted = [NSMutableDictionary dictionary];
        for (NSString *fileID in selected) {
            NSURL *url = [self.httpServer uniqueDestinationURLForFileName:files[fileID][@"fileName"] destination:destination];
            if (url) {
                paths[fileID] = url.path;
                accepted[fileID] = files[fileID];
            }
        }
        if (accepted.count) [self beginReceivingSession:sessionID senderInfo:self.webRTCReceiveSender
            files:accepted destination:destination];
        [self.webRTC sendCommand:@{@"action": @"accept", @"sessionId": sessionID, @"paths": paths, @"pair": @(pair)}];
    };
    BOOL paired = [self.webRTCReceiveSender[@"fingerprint"] length] > 0;
    if (self.settingsStore.quickSave || (self.settingsStore.quickSaveFromFavorites && paired)) {
        accept([NSSet setWithArray:files.allKeys], self.settingsStore.destination, NO);
    } else {
        [self presentIncomingRequest:self.webRTCReceiveSender files:files requestID:sessionID browserDownload:NO canPair:!paired completion:accept];
    }
}

- (void)finishWebRTCReceiveWithError:(NSString *)error {
    if (error.length) [self addDiagnostic:error];
    NSString *requestID = self.webRTCReceiveID;
    LSTransfer *transfer = requestID ? self.incomingTransfers[requestID] : nil;
    self.webRTCReceiveID = nil;
    self.webRTCReceiveSender = nil;
    if (requestID) [self httpServer:self.httpServer didWithdrawRequest:requestID];
    [self finishIncomingTransfer:transfer state:error.length ? LSReceiveStateFailed : LSReceiveStateFinished
        message:error.length ? error : NSLocalizedString(@"Received", nil)];
    [self updateTransferDisplay];
    [self applyPendingServiceChanges];
}

- (void)httpServer:(LSHTTPServer *)server confirmIncomingTransferFrom:(NSDictionary *)senderInfo
              files:(NSDictionary<NSString *, NSDictionary *> *)files requestID:(NSString *)requestID
    browserDownload:(BOOL)browserDownload completion:(LSFileRequestDecision)completion {
    NSString *verifiedHost = senderInfo[@"verifiedHost"];
    NSNumber *port = [senderInfo[@"port"] isKindOfClass:[NSNumber class]] ? senderInfo[@"port"] : nil;
    BOOL canPair = !browserDownload && verifiedHost.length && port.unsignedIntegerValue > 0 && port.unsignedIntegerValue <= UINT16_MAX;
    [self presentIncomingRequest:senderInfo files:files requestID:requestID browserDownload:browserDownload canPair:canPair
                      completion:^(NSSet *selected, NSString *destination, BOOL pair) {
        if (pair && selected.count) [self storeFavorite:[[LSDevice alloc] initWithAnnouncement:senderInfo host:verifiedHost] paired:YES];
        completion(selected, destination);
    }];
}

- (void)presentIncomingRequest:(NSDictionary *)senderInfo files:(NSDictionary<NSString *, NSDictionary *> *)files
                     requestID:(NSString *)requestID browserDownload:(BOOL)browserDownload canPair:(BOOL)canPair
                    completion:(void (^)(NSSet<NSString *> *, NSString *, BOOL))completion {
    if (!files.count || self.incomingRequestPanel) {
        completion([NSSet set], self.settingsStore.destination, NO);
        return;
    }
    LSIncomingRequestPanel *panel = [[LSIncomingRequestPanel alloc] initWithSender:senderInfo files:files
        requestID:requestID destination:self.settingsStore.destination browserDownload:browserDownload canPair:canPair];
    self.incomingRequestPanel = panel;
    [self showMainWindow:self];
    [self.window beginSheet:panel completionHandler:^(NSModalResponse response) {
        self.incomingRequestPanel = nil;
        BOOL accepted = response == NSModalResponseOK;
        completion(accepted ? panel.selectedIDs : [NSSet set], panel.destination, accepted && panel.pair);
    }];
}

- (void)httpServer:(LSHTTPServer *)server didWithdrawRequest:(NSString *)requestID {
    LSIncomingRequestPanel *panel = self.incomingRequestPanel;
    if ([panel.requestID isEqualToString:requestID]) [panel decline:self];
}

- (void)httpServer:(LSHTTPServer *)server didReceiveTextMessage:(NSString *)message fromSender:(NSDictionary *)senderInfo { NSString *sender = senderInfo[@"alias"] ?: NSLocalizedString(@"LocalSend device", nil); [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Message from %@", nil), sender]]; if (self.settingsStore.saveHistory) [self.settingsStore addHistoryEntry:@{@"fileName": message, @"message": message, @"senderAlias": sender, @"date": [NSDate date], @"isMessage": @YES}]; NSAlert *alert = [[NSAlert alloc] init]; alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"Message from %@", nil), sender]; alert.informativeText = message; [alert addButtonWithTitle:NSLocalizedString(@"Copy Message", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)]; [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) { if (response == NSAlertFirstButtonReturn) { NSPasteboard *board = [NSPasteboard generalPasteboard]; [board clearContents]; [board setString:message forType:NSPasteboardTypeString]; } }]; }
- (void)httpServer:(LSHTTPServer *)server didSaveFileAtURL:(NSURL *)url fileInfo:(NSDictionary *)info fromSender:(NSDictionary *)senderInfo { NSString *sender = senderInfo[@"alias"] ?: NSLocalizedString(@"LocalSend device", nil); NSString *name = info[@"fileName"] ?: url.lastPathComponent; [self addDiagnostic:[NSString stringWithFormat:NSLocalizedString(@"Received %@ from %@", nil), name, sender]]; if (self.settingsStore.saveHistory) [self.settingsStore addHistoryEntry:@{@"fileName": name, @"path": url.path, @"senderAlias": sender, @"date": [NSDate date], @"size": info[@"size"] ?: @0, @"fileType": info[@"fileType"] ?: @""}]; }
- (void)addDiagnostic:(NSString *)message { if (!message.length) return; [self.diagnostics insertObject:@{@"date": [NSDate date], @"message": message} atIndex:0]; if (self.diagnostics.count > 500) [self.diagnostics removeLastObject]; if ([self.currentSection isEqualToString:@"Diagnostics"]) [self.diagnosticTableView reloadData]; }

@end
