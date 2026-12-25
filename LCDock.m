// LCDock - LiveContainer Dock switcher (standalone tweak dylib), video layout:
// star bead (drag freely, tap to expand); vertical dock flush to the
// left/right edge; drag bead/dock to the bottom for a horizontal bottom
// dock, to a side for vertical. Slow slide: finger magnification +
// single-task launch (classic, replaces the previous app; sign-first),
// edge auto-scroll reaches every app; an easy flick or long slide pages
// through all apps and snaps to a whole page. Tap switches, home
// returns. No hooks / no swizzling.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <stdlib.h>
#import <objc/runtime.h>
#import <string.h>
#import <math.h>
#import <ImageIO/ImageIO.h>
#import <unistd.h>
#import <signal.h>
#import <errno.h>
#import <stdarg.h>
#import <dlfcn.h>

static NSString *LCDStr(id v) { return [v isKindOfClass:NSString.class] ? v : nil; }

// Live LCAppInfo tracker (same route as the confirmed theme fix):
// signing through LC's own live app-info object works; a freshly
// allocated LCAppInfo let errno=85 through on device.
static NSLock *LCDAppInfoLock = nil;
static NSHashTable<id> *LCDLiveAppInfos = nil;
typedef void * (*LCDRawInitIMP)(void *, SEL, __unsafe_unretained NSString *);
static LCDRawInitIMP LCDOrigAppInfoInitIMP = NULL;
static void *LCDTrackedAppInfoInit(void *selfPtr, SEL _cmd, __unsafe_unretained NSString *bundlePath) {
    void *result = LCDOrigAppInfoInitIMP ? LCDOrigAppInfoInitIMP(selfPtr, _cmd, bundlePath) : selfPtr;
    if (result && LCDAppInfoLock && LCDLiveAppInfos) {
        __unsafe_unretained id obj = (__bridge id)result;
        [LCDAppInfoLock lock];
        [LCDLiveAppInfos addObject:obj];
        [LCDAppInfoLock unlock];
    }
    return result;
}
static void LCDInstallAppInfoTracker(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCDAppInfoLock = [NSLock new];
        LCDLiveAppInfos = [NSHashTable weakObjectsHashTable];
        Class cls = NSClassFromString(@"LCAppInfo");
        if (!cls) cls = NSClassFromString(@"LiveContainerSwiftUI.LCAppInfo");
        if (!cls) return;
        SEL initSel = NSSelectorFromString(@"initWithBundlePath:");
        Method m = class_getInstanceMethod(cls, initSel);
        if (!m) return;
        IMP cur = method_getImplementation(m);
        if (!cur || cur == (IMP)LCDTrackedAppInfoInit) return;
        LCDOrigAppInfoInitIMP = (LCDRawInitIMP)cur;
        method_setImplementation(m, (IMP)LCDTrackedAppInfoInit);
    });
}
static id LCDLiveAppInfoForPath(NSString *path) {
    if (!path.length || !LCDAppInfoLock || !LCDLiveAppInfos) return nil;
    NSString *target = path.stringByStandardizingPath;
    [LCDAppInfoLock lock];
    NSArray<id> *snapshot = LCDLiveAppInfos.allObjects;
    [LCDAppInfoLock unlock];
    for (id obj in snapshot) {
        SEL sel = NSSelectorFromString(@"bundlePath");
        if (![obj respondsToSelector:sel]) continue;
        NSString *bp = LCDStr(((id (*)(id, SEL))objc_msgSend)(obj, sel));
        if (bp.length && [bp.stringByStandardizingPath isEqualToString:target])
            return obj;
    }
    return nil;
}

// Position/state in the LC app-group suite so host and every guest
// process agree on which side the dock is on (per-process defaults
// made it jump to the other side when switching apps).
static NSUserDefaults *LCDDefaults(void) {
    static NSUserDefaults *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.kdt.livecontainer.shared"]
            ?: NSUserDefaults.standardUserDefaults;
    });
    return d;
}

// Position state file in the LC home Documents folder: the SAME
// physical file for host (NSHomeDirectory = LC container) and every
// guest (LC_HOME_PATH = LC container). The app-group suite defaults
// above are NOT shared with guests (guest has no such entitlement /
// LC hooks redirect the group container), so a guest read stale
// defaults and the dock jumped back to the left on opening an app.
static NSArray<NSString *> *LCDSharedDirs(void) {
    static NSArray<NSString *> *dirs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        const char *raw = getenv("LC_HOME_PATH");
        NSString *home = (raw && raw[0]) ? [NSString stringWithUTF8String:raw]
                                         : NSHomeDirectory();
        if (home.length)
            [out addObject:[home stringByAppendingPathComponent:@"Documents"]];
        NSString *group = nil;
        SEL groupSel = NSSelectorFromString(@"lcAppGroupPath");
        if ([NSUserDefaults respondsToSelector:groupSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, groupSel);
            group = [v isKindOfClass:NSURL.class] ? [(NSURL *)v path]
                    : ([v isKindOfClass:NSString.class] ? v : nil);
        }
        if (!group.length) {
            Class shared = NSClassFromString(@"LCSharedUtils");
            SEL pathSel = NSSelectorFromString(@"appGroupPath");
            if (shared && [shared respondsToSelector:pathSel]) {
                id v = ((id (*)(id, SEL))objc_msgSend)(shared, pathSel);
                group = [v isKindOfClass:NSURL.class] ? [(NSURL *)v path]
                        : ([v isKindOfClass:NSString.class] ? v : nil);
            }
        }
        if (group.length) {
            NSString *dir = [group stringByAppendingPathComponent:@"LCDock"];
            [NSFileManager.defaultManager createDirectoryAtPath:dir
                withIntermediateDirectories:YES attributes:nil error:nil];
            if (![out containsObject:dir]) [out addObject:dir];
        }
        dirs = [out copy];
    });
    return dirs;
}
static NSArray<NSString *> *LCDSharedPaths(NSString *name) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *dir in LCDSharedDirs())
        [out addObject:[dir stringByAppendingPathComponent:name]];
    return out;
}
static NSString *LCDStatePath(void) {
    return LCDSharedPaths(@"LCDock-state.plist").firstObject;
}
static void LCDWriteShared(NSDictionary *d, NSString *name) {
    for (NSString *path in LCDSharedPaths(name))
        [d writeToFile:path atomically:YES];
}
// Newest copy wins: whichever location is truly shared carries the
// freshest write from the process that last saved.
static NSDictionary *LCDReadSharedNewest(NSString *name) {
    NSDictionary *best = nil;
    NSDate *bestDate = nil;
    for (NSString *path in LCDSharedPaths(name)) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![d isKindOfClass:NSDictionary.class] || !d.count) continue;
        NSDate *date = [NSFileManager.defaultManager
            attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        if (!best || (date && [date compare:bestDate] == NSOrderedDescending)) {
            best = d; bestDate = date;
        }
    }
    return best;
}
static NSDictionary *LCDLoadState(void) {
    NSDictionary *d = LCDReadSharedNewest(@"LCDock-state.plist");
    if ([d isKindOfClass:NSDictionary.class] && d.count) return d;
    // Migrate once from the old defaults (host value wins).
    NSUserDefaults *u = LCDDefaults();
    if ([u objectForKey:@"LCDock.centerX"] || [u objectForKey:@"LCDock.onRight"]) {
        NSDictionary *m = @{@"horizontal": @([u boolForKey:@"LCDock.horizontal"]),
                 @"onRight": @([u boolForKey:@"LCDock.onRight"]),
                 @"centerX": @([u doubleForKey:@"LCDock.centerX"]),
                 @"centerY": @([u doubleForKey:@"LCDock.centerY"])};
        // Only the host seeds the file (its defaults hold the true
        // side); a guest migrating first would seed its stale side.
        const char *raw = getenv("LC_HOME_PATH");
        BOOL isGuest = raw && raw[0] &&
            ![NSHomeDirectory() isEqualToString:[NSString stringWithUTF8String:raw]];
        if (!isGuest) LCDWriteShared(m, @"LCDock-state.plist");
        return m;
    }
    return nil;
}
// Older builds pinned the horizontal dock flush to the very bottom
// (centerY ~0.98, over the home indicator). Heal that saved position
// up once; version 2 state may rest anywhere the user drops it.
static double LCDHealedCenterY(BOOL horizontal, double cy, NSInteger version) {
    if (horizontal && version < 2 && cy > 0.94) return 0.925;
    return cy;
}
// Bottom dock snaps to the position in the owner's screenshot:
// centred horizontally, pill bottom ~114pt above the screen bottom
// (just above LiveContainer's tab bar), never free-floating.
static double LCDockBottomCenterY(double height) {
    double fromBottom = height > 600 ? 142 : 62;
    double y = height - fromBottom;
    return y < 88 ? 88 : y;
}
static void LCDSaveState(BOOL horizontal, BOOL onRight, double cx, double cy,
                         BOOL collapsed) {
    NSDictionary *d = @{@"horizontal": @(horizontal), @"onRight": @(onRight),
                        @"centerX": @(cx), @"centerY": @(cy),
                        @"collapsed": @(collapsed),
                        @"version": @2};
    LCDWriteShared(d, @"LCDock-state.plist");
    NSUserDefaults *u = LCDDefaults(); // mirror for host-side readers
    [u setBool:horizontal forKey:@"LCDock.horizontal"];
    [u setBool:onRight forKey:@"LCDock.onRight"];
    [u setDouble:cx forKey:@"LCDock.centerX"];
    [u setDouble:cy forKey:@"LCDock.centerY"];
    [u synchronize];
}
// Collapse/expand is shared too: host and guest are one dock, so the
// process that takes over must appear exactly as the other left it.
// Preserve the saved position fields (a stale process must not
// overwrite the side/anchor with its own old values).
static void LCDSaveCollapsed(BOOL collapsed) {
    NSMutableDictionary *d = [LCDLoadState() mutableCopy]
        ?: [NSMutableDictionary dictionary];
    d[@"collapsed"] = @(collapsed);
    if (!d[@"version"]) d[@"version"] = @2;
    LCDWriteShared(d, @"LCDock-state.plist");
}

// Single-dock ownership. The plugin loads in the host AND in every
// guest, and LC composites several processes' windows at once, so
// every process that merely *thinks* it may show its bead produces
// a duplicate bead wandering at that process's stale position
// (owner screenshots 2026-12-24: host dock right + guest bead
// left; two beads stacked on the right; "多出来的到处跑").
// Earlier host-heartbeat arbitration failed because (a) a
// relinquished heartbeat let EVERY foreground-inactive guest show
// its bead, not just the front one, and (b) handover paths wrote
// the relinquish from a different process than the one whose
// window stayed visible, and a suspended process cannot hide
// itself afterwards.
// Rule now: only the process whose dock scene is
// ForegroundActive may show the dock. iOS keeps exactly one such
// scene (LC home: host active; virtual multitask: guest active,
// host inactive; native/classic guest: guest active), so exactly
// one dock can be visible. Every other process hides
// synchronously on scene deactivation / resign-active /
// background -- before it can be suspended -- and relinquishes
// the owner claim. The claim file is only a tie-breaker for the
// brief transition where two processes both report active: a
// fresh claim by another live pid wins, the loser stays hidden
// until the claim is relinquished or stales (2s).
static NSString *LCDOwnerPath(void) {
    return LCDSharedPaths(@"LCDock-owner.plist").firstObject;
}
static void LCDClaimDockOwnership(void) {
    LCDWriteShared(@{@"pid": @((long)getpid()),
                     @"ts": @([NSDate timeIntervalSinceReferenceDate])},
                   @"LCDock-owner.plist");
}
// Only the claim holder may relinquish: a guest tapping an icon
// must not clear the host's claim while the host window is the
// visible one (that was a duplicate-bead path).
static void LCDRelinquishDockOwnership(void) {
    for (NSString *path in LCDSharedPaths(@"LCDock-owner.plist")) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([d[@"pid"] longValue] != (long)getpid()) continue;
        [@{@"pid": @((long)getpid()), @"ts": @0}
            writeToFile:path atomically:YES];
    }
}
// YES when another process holds a fresh claim in ANY shared
// location. Freshness is timestamp-only: the owner refreshes
// every 0.5s, a dead owner's claim stales within 1.6s.
static BOOL LCDOtherProcessOwnsDock(void) {
    double now = [NSDate timeIntervalSinceReferenceDate];
    for (NSString *path in LCDSharedPaths(@"LCDock-owner.plist")) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        double ts = [d[@"ts"] doubleValue];
        long pid = [d[@"pid"] longValue];
        if (ts > 0 && pid > 0 && pid != (long)getpid() && now - ts < 0.7)
            return YES;
    }
    return NO;
}


// Guest -> host launch request. Tapping an icon inside a guest used
// to go down launchClassicApp (single-task): the previous app was
// replaced/dropped, so switching looked like single-task mode even
// though the host route was multitask. A guest now writes the
// request to the shared LC Documents folder and posts a Darwin
// notification; the host process claims it and opens/switches the
// multitask window, preserving every running app.
static NSString *LCDRequestPath(void) {
    const char *raw = getenv("LC_HOME_PATH");
    NSString *home = (raw && raw[0]) ? [NSString stringWithUTF8String:raw]
                                     : NSHomeDirectory();
    return [[home stringByAppendingPathComponent:@"Documents"]
        stringByAppendingPathComponent:@"LCDock-launch.plist"];
}
static NSString *LCDRunningPath(void) {
    const char *raw = getenv("LC_HOME_PATH");
    NSString *home = (raw && raw[0]) ? [NSString stringWithUTF8String:raw]
                                     : NSHomeDirectory();
    return [[home stringByAppendingPathComponent:@"Documents"]
        stringByAppendingPathComponent:@"LCDock-running.plist"];
}
static NSString *const LCDRequestNotification = @"com.pc768.LCDock.launch";
static void LCDPostRequestNotification(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)LCDRequestNotification, NULL, NULL, YES);
}
// Shared diagnostic log (host + guests append to the same file in LC
// Documents). Switching crashes left no evidence; this records the
// route taken for every switch/launch so the next crash is traceable.
static void LCDLog(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSLog(@"[LCDock] %@", msg);
        const char *raw = getenv("LC_HOME_PATH");
        NSString *home = (raw && raw[0]) ? [NSString stringWithUTF8String:raw]
                                         : NSHomeDirectory();
        NSString *path = [[home stringByAppendingPathComponent:@"Documents"]
            stringByAppendingPathComponent:@"LCDock.log"];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 512 * 1024)
            [fm removeItemAtPath:path error:nil];
        if (![fm fileExistsAtPath:path])
            [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return;
        [fh seekToEndOfFile];
        NSString *line = [NSString stringWithFormat:@"%.3f pid=%d %@\n",
            [NSDate timeIntervalSinceReferenceDate], getpid(), msg];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } @catch (__unused NSException *e) {}
}

// Shared apps load tweaks from <AppGroup>/LiveContainer/Tweaks, NOT
// the private Documents/Tweaks the host/private guests use (LC
// LCBootstrap isSharedBundle branch). So a dock installed only in
// the private folder never appears inside shared apps, and a tweak
// deleted from the private folder (owner's LC-iOSNative home
// button, 2026-12-25) keeps loading in shared apps from its shared
// copy. Host fix: copy this very file (already signed by LC on
// import; byte copy keeps the signature) into the shared tweaks
// folder, drop stale LCDock copies under other names there, and
// remove the LC-iOSNative copy the owner already deleted from the
// private folder and asked to be rid of. Runs once per host
// process, off the main thread.
static void LCDSyncSharedTweaks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @try {
                NSString *group = nil;
                for (NSString *dir in LCDSharedDirs()) {
                    if ([dir.lastPathComponent isEqualToString:@"LCDock"])
                        group = dir.stringByDeletingLastPathComponent;
                }
                if (!group.length) {
                    LCDLog(@"shared tweaks sync: no app group path");
                    return;
                }
                NSString *tweaks = [[group
                    stringByAppendingPathComponent:@"LiveContainer"]
                    stringByAppendingPathComponent:@"Tweaks"];
                NSFileManager *fm = NSFileManager.defaultManager;
                [fm createDirectoryAtPath:tweaks
                    withIntermediateDirectories:YES attributes:nil error:nil];
                Dl_info info;
                NSString *selfPath = nil;
                if (dladdr((void *)LCDSyncSharedTweaks, &info) && info.dli_fname)
                    selfPath = [NSString stringWithUTF8String:info.dli_fname];
                NSString *dest = [tweaks
                    stringByAppendingPathComponent:@"LCDock.dylib"];
                BOOL samePlace = selfPath.length &&
                    [selfPath.stringByStandardizingPath
                        isEqualToString:dest.stringByStandardizingPath];
                if (selfPath.length && !samePlace) {
                    NSData *mine = [NSData dataWithContentsOfFile:selfPath];
                    NSData *theirs = [NSData dataWithContentsOfFile:dest];
                    if (mine.length && ![mine isEqualToData:theirs]) {
                        BOOL ok = [mine writeToFile:dest atomically:YES];
                        LCDLog(@"shared tweaks sync: LCDock copy %@ (%lu bytes)",
                               ok ? @"ok" : @"FAILED",
                               (unsigned long)mine.length);
                    } else {
                        LCDLog(@"shared tweaks sync: LCDock already current");
                    }
                } else {
                    LCDLog(@"shared tweaks sync: self path %@",
                           selfPath ?: @"unknown");
                }
                for (NSString *name in
                     [fm contentsOfDirectoryAtPath:tweaks error:nil]) {
                    NSString *lower = name.lowercaseString;
                    BOOL staleDock = [lower hasPrefix:@"lcdock"] &&
                        [lower hasSuffix:@".dylib"] &&
                        ![name isEqualToString:@"LCDock.dylib"];
                    BOOL nativeHome = [lower hasPrefix:@"lc-iosnative"] &&
                        [lower hasSuffix:@".dylib"];
                    if (staleDock || nativeHome) {
                        BOOL ok = [fm removeItemAtPath:
                            [tweaks stringByAppendingPathComponent:name]
                            error:nil];
                        LCDLog(@"shared tweaks sync: removed %@ %@",
                               name, ok ? @"ok" : @"FAILED");
                    }
                }
            } @catch (NSException *e) {
                LCDLog(@"shared tweaks sync exception %@",
                       e.reason ?: e.name);
            }
        });
    });
}

@interface LCDockApp : NSObject
@property (nonatomic, copy) NSString *folderName;   // e.g. Foo.app
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *bundleId;
@property (nonatomic, copy) NSString *uuid;
@property (nonatomic, copy) NSString *iconPath;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, copy) NSString *rootPath;
@property (nonatomic, assign) NSInteger multitaskSpecified; // 0 default 1 no 2 yes
@property (nonatomic, assign) BOOL classicOnly;
@property (nonatomic, assign) BOOL sharedApp;
@end
@implementation LCDockApp
@end

@interface LCDockWindow : UIWindow
@property (nonatomic, weak) UIView *dockView;
@property (nonatomic, weak) UIView *handleView;
@property (nonatomic, assign) BOOL dockExpanded;
@end
@implementation LCDockWindow
// Never become key: LCUtils.launchMultitaskGuestApp picks
// connectedScenes.anyObject.keyWindow.rootViewController as the
// parent for the virtual-window child VC. When this dock window was
// key, that parent was our plain UIViewController while the window
// view already lived under LC's SwiftUI hosting VC, and UIKit threw
// "child view controller should have parent ... but requested
// parent is UIViewController" (owner screenshot 2026-12-24).
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeFirstResponder { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // The x badge sits outside the icon and outside the dock pill;
    // UIKit would not hit a subview outside its parent's bounds.
    if (self.dockExpanded && self.dockView) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:self.dockView];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v.tag >= 9200 && !v.hidden && v.alpha > 0.01) {
                CGPoint inBadge = [v convertPoint:point fromView:self];
                // 20pt badge, 42pt tap target: the x must be easy
                // to hit where it sits on the icon corner.
                if (CGRectContainsPoint(CGRectInset(v.bounds, -11, -11), inBadge))
                    return v;
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit && hit != self && hit != self.rootViewController.view) return hit;
    // Expanded: claim blank-area taps so a tap outside the dock
    // collapses it back to the bead (menu behaviour; that one tap is
    // consumed). Collapsed: everything except the bead passes through.
    if (self.dockExpanded) return self.rootViewController.view;
    return nil;
}
@end

@interface LCDockController : NSObject
@property (nonatomic, strong) LCDockWindow *window;
@property (nonatomic, strong) UIView *dock;
@property (nonatomic, strong) UIVisualEffectView *dockBG;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *handle;
@property (nonatomic, strong) NSMutableArray<UIButton *> *buttons;
@property (nonatomic, strong) NSArray<LCDockApp *> *apps;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *iconCache;
@property (nonatomic, assign) BOOL horizontal;
@property (nonatomic, assign) BOOL onRight;
@property (nonatomic, assign) BOOL collapsed;
@property (nonatomic, assign) NSInteger dragIndex;
@property (nonatomic, copy) NSString *lastRunningKey;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, assign) CGFloat panStartOffset;
@property (nonatomic, assign) BOOL panScrolled;
@property (nonatomic, assign) BOOL draggingDock;
@property (nonatomic, assign) BOOL suppressNextTap;
@property (nonatomic, assign) CGPoint dragGrabOffset;
@property (nonatomic, assign) CGPoint lastDragPoint;
@property (nonatomic, assign) NSTimeInterval lastDragTime;
@property (nonatomic, assign) CGFloat dragVelocityX;
@property (nonatomic, assign) CGFloat centerXFrac;
@property (nonatomic, assign) CGFloat centerYFrac;
@property (nonatomic, assign) NSInteger liveIndex;
@property (nonatomic, assign) NSTimeInterval lastLiveSwitch;
@property (nonatomic, strong) NSTimer *autoScrollTimer;
@property (nonatomic, assign) CGFloat autoScrollSpeed;
@property (nonatomic, assign) CGPoint lastPanPoint;
@property (nonatomic, assign) BOOL panPaging;
@property (nonatomic, strong) CADisplayLink *snapLink;
@property (nonatomic, assign) CGFloat snapFrom;
@property (nonatomic, assign) CGFloat snapTo;
@property (nonatomic, assign) NSTimeInterval snapStart;
@property (nonatomic, assign) NSTimeInterval snapDuration;
@property (nonatomic, assign) NSInteger lastHiddenBucket;
@property (nonatomic, copy) NSString *lastPageText;
@property (nonatomic, strong) NSMutableSet<NSString *> *iconLoading;
@property (nonatomic, strong) CADisplayLink *holdLink;
@property (nonatomic, assign) CGFloat holdDirection;
@property (nonatomic, assign) NSTimeInterval holdStart;
@property (nonatomic, assign) BOOL holdScrolling;
@property (nonatomic, assign) CGFloat panPageStartOffset;
@property (nonatomic, assign) CGFloat panPageStartTranslation;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, assign) BOOL panActive;
@property (nonatomic, assign) BOOL closeMode;
@property (nonatomic, strong) NSSet<NSString *> *runningUUIDs;
@property (nonatomic, assign) NSTimeInterval lastRunningRefresh;
@property (nonatomic, assign) BOOL panMovingDock;
@property (nonatomic, assign) CGFloat panMoveStartRootY;
@property (nonatomic, assign) CGFloat panMoveStartCenterY;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *launchingUUIDs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *closedUUIDs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *signingUUIDs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *launchErrorCounts;
@property (nonatomic, assign) BOOL requestProcessScheduled;
@property (nonatomic, assign) NSTimeInterval lastLaunchAt;
@property (nonatomic, assign) NSTimeInterval lastHostSwitchAt;
@property (nonatomic, assign) BOOL installScheduled;
@property (nonatomic, assign) BOOL guestDockHidden;
@property (nonatomic, copy) NSString *lastOpenedUUID;
@property (nonatomic, strong) NSTimer *ownerTimer;
@property (nonatomic, assign) BOOL didFirstInstall;
@property (nonatomic, assign) NSTimeInterval hostInactiveSince;
@property (nonatomic, copy) NSString *homeAfterCloseUUID;
+ (instancetype)shared;
- (void)processLaunchRequest;
- (void)installNow;
- (void)syncFromSharedState;
- (void)updateOwnerVisibility;
- (void)hideDockForHandover:(NSString *)why;
- (void)ensureFullscreenFront;
- (void)refreshRunningSetForced:(BOOL)forced;
- (CGFloat)pageLength;
- (void)snapToOffset:(CGFloat)target velocity:(CGFloat)axisV;
- (void)stopHoldScroll;
- (void)resetMagnificationImmediate;
- (void)showPageIndicatorForOffset:(CGFloat)offset;
- (CGFloat)maxPageOffset;
- (CGFloat)currentOffset;
- (void)prefetchIconsAroundOffset:(CGFloat)offset;
- (BOOL)openExistingWindowForApp:(LCDockApp *)app;
- (BOOL)isAppLaunching:(LCDockApp *)app;
- (NSString *)decoratedUUID:(UIViewController *)vc;
- (void)updateRunningIndicators;
- (void)layoutDock;
- (void)goHome;
- (void)goHomeClassic;
- (BOOL)closeApp:(LCDockApp *)app;
- (void)returnHomeIfLastClosed:(LCDockApp *)app;
- (void)collapseDock;
- (void)launchApp:(LCDockApp *)app;
- (void)launchClassicApp:(LCDockApp *)app;
- (BOOL)launchMultitaskApp:(LCDockApp *)app;
- (BOOL)launchMultitaskApp:(LCDockApp *)app signedRetry:(BOOL)signedRetry;
- (BOOL)activateRunningWindowForApp:(LCDockApp *)app;
- (NSDictionary *)nativeTaskForApp:(LCDockApp *)app;
- (BOOL)bringVirtualWindowToFront:(LCDockApp *)app;
- (void)ensureContainer:(LCDockApp *)app;
- (void)signIfNeeded:(LCDockApp *)app
                then:(void (^)(BOOL success, NSString *errorInfo))then;
- (void)launchAfterSigning:(LCDockApp *)app;
@end


static void LCDockRequestCallback(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[LCDockController shared] processLaunchRequest];
    });
}

@implementation LCDockController

+ (instancetype)shared {
    static LCDockController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [LCDockController new]; });
    return c;
}

- (instancetype)init {
    if ((self = [super init])) {
        _buttons = [NSMutableArray array];
        _iconCache = [NSMutableDictionary dictionary];
        _iconLoading = [NSMutableSet set];
        _lastHiddenBucket = NSIntegerMin;
        _dragIndex = -1;
        _liveIndex = -1;
        _launchingUUIDs = [NSMutableDictionary dictionary];
        _closedUUIDs = [NSMutableDictionary dictionary];
        _signingUUIDs = [NSMutableDictionary dictionary];
        _launchErrorCounts = [NSMutableDictionary dictionary];
        NSDictionary *st = LCDLoadState();
        _horizontal = [st[@"horizontal"] boolValue];
        _onRight = [st[@"onRight"] boolValue];
        // One dock across processes: start collapsed/expanded exactly
        // as the previous owner left it (bead on first ever run).
        _collapsed = st[@"collapsed"] ? [st[@"collapsed"] boolValue] : YES;
        _centerXFrac = [st[@"centerX"] doubleValue];
        _centerYFrac = [st[@"centerY"] doubleValue];
        // Self-heal a corrupted saved position from an older build
        // (bead restored into the top corner, overlapping the clock):
        // a vertical bead centre near the very top/bottom is not a
        // usable resting place, reset it to mid-edge.
        if (!isfinite(_centerXFrac) || _centerXFrac <= 0 || _centerXFrac > 1)
            _centerXFrac = _onRight ? 0.96 : 0.04;
        if (!isfinite(_centerYFrac) || _centerYFrac <= 0 || _centerYFrac > 1 ||
            (!_horizontal && (_centerYFrac < 0.09 || _centerYFrac > 0.91)))
            _centerYFrac = _horizontal ? 0.925 : 0.5;
        _centerYFrac = LCDHealedCenterY(_horizontal, _centerYFrac,
                                        [st[@"version"] integerValue]);
    }
    return self;
}

#pragma mark - App scan

- (NSArray<NSString *> *)appRoots {
    // Rewrite: only LC's two real app roots, private first (the same
    // order LCSharedUtils.findBundleWithBundleId resolves). Extra
    // guessed roots / wrapper folders produced relative paths LC
    // cannot resolve, so taps silently opened nothing.
    NSMutableArray *roots = [NSMutableArray array];
    const char *raw = getenv("LC_HOME_PATH");
    NSString *home = (raw && raw[0]) ? [NSString stringWithUTF8String:raw] : NSHomeDirectory();
    if (home.length)
        [roots addObject:[home stringByAppendingPathComponent:@"Documents/Applications"]];
    NSString *group = nil;
    SEL groupSel = NSSelectorFromString(@"lcAppGroupPath");
    if ([NSUserDefaults respondsToSelector:groupSel])
        group = LCDStr(((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, groupSel));
    if (!group.length) {
        Class shared = NSClassFromString(@"LCSharedUtils");
        SEL pathSel = NSSelectorFromString(@"appGroupPath");
        if ([shared respondsToSelector:pathSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(shared, pathSel);
            group = [v isKindOfClass:NSURL.class] ? [(NSURL *)v path] : LCDStr(v);
        }
    }
    if (group.length) {
        NSString *sharedRoot = [group stringByAppendingPathComponent:@"LiveContainer/Applications"];
        if (![roots containsObject:sharedRoot]) [roots addObject:sharedRoot];
    }
    return roots;
}

- (NSString *)iconPathForApp:(NSString *)folder info:(NSDictionary *)info {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *icons = [info[@"CFBundleIcons"] isKindOfClass:NSDictionary.class] ? info[@"CFBundleIcons"] : nil;
    NSDictionary *primary = [icons[@"CFBundlePrimaryIcon"] isKindOfClass:NSDictionary.class] ? icons[@"CFBundlePrimaryIcon"] : nil;
    for (id n in (NSArray *)([primary[@"CFBundleIconFiles"] isKindOfClass:NSArray.class] ? primary[@"CFBundleIconFiles"] : @[]))
        if (LCDStr(n)) [names addObject:n];
    for (id n in (NSArray *)([info[@"CFBundleIconFiles"] isKindOfClass:NSArray.class] ? info[@"CFBundleIconFiles"] : @[]))
        if (LCDStr(n)) [names addObject:n];
    if (LCDStr(info[@"CFBundleIconFile"])) [names addObject:info[@"CFBundleIconFile"]];
    [names addObjectsFromArray:@[@"LCAppIconLight", @"LCAppIconDark",
                                 @"AppIcon60x60", @"AppIcon", @"Icon", @"icon"]];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil; unsigned long long bestSize = 0;
    for (NSString *name in names) {
        for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png", @""]) {
            NSString *path = [folder stringByAppendingPathComponent:[name stringByAppendingString:suffix]];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            if (size > bestSize) { bestSize = size; best = path; }
        }
    }
    if (best) return best;
    // Fallback: largest png with icon-ish name in bundle root.
    for (NSString *entry in [fm contentsOfDirectoryAtPath:folder error:nil]) {
        NSString *lower = entry.lowercaseString;
        if (![lower hasSuffix:@".png"]) continue;
        if (![lower containsString:@"icon"] && ![lower containsString:@"appicon"]) continue;
        NSString *path = [folder stringByAppendingPathComponent:entry];
        unsigned long long size = [[fm attributesOfItemAtPath:path error:nil][NSFileSize] unsignedLongLongValue];
        if (size > bestSize) { bestSize = size; best = path; }
    }
    return best;
}

- (NSArray<LCDockApp *> *)scanAppsList {
    // Every installed app, no cap: hidden/locked included, bundles with
    // a missing/unreadable Info.plist still listed by folder name, and
    // wrapper folders containing an inner .app are recognized too.
    NSMutableArray<LCDockApp *> *list = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *root in [self appRoots]) {
        NSArray<NSString *> *entries = [[fm contentsOfDirectoryAtPath:root error:nil]
            sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        for (NSString *entry in entries) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *entryPath = [root stringByAppendingPathComponent:entry];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:entryPath isDirectory:&isDir] || !isDir) continue;
            // LC only launches top-level Foo.app folders; a wrapper
            // folder's relative path is not a valid selected value.
            if (![entry.lowercaseString hasSuffix:@".app"]) continue;
            NSString *folder = entryPath;
            NSString *relative = entry;
            NSString *key = relative.lowercaseString;
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                  [folder stringByAppendingPathComponent:@"Info.plist"]];
            if (![info isKindOfClass:NSDictionary.class]) info = @{};
            NSDictionary *lc = [NSDictionary dictionaryWithContentsOfFile:
                                [folder stringByAppendingPathComponent:@"LCAppInfo.plist"]];
            if (![lc isKindOfClass:NSDictionary.class]) lc = @{};
            NSString *uuid = LCDStr(lc[@"LCDataUUID"]);
            if (!uuid.length) {
                NSArray *containers = [lc[@"LCContainers"] isKindOfClass:NSArray.class]
                    ? lc[@"LCContainers"] : nil;
                for (id c in containers ?: @[]) {
                    if ([c isKindOfClass:NSDictionary.class] &&
                        LCDStr(c[@"folderName"]).length) {
                        uuid = c[@"folderName"];
                        break;
                    }
                }
            }
            LCDockApp *app = [LCDockApp new];
            app.bundlePath = folder;
            app.rootPath = root;
            app.folderName = relative;
            app.title = LCDStr(info[@"CFBundleDisplayName"]) ?: LCDStr(info[@"CFBundleName"])
                        ?: relative.lastPathComponent.stringByDeletingPathExtension;
            app.bundleId = LCDStr(info[@"CFBundleIdentifier"])
                           ?: LCDStr(lc[@"LCBundleIdentifier"]) ?: @"";
            app.uuid = uuid ?: @"";
            app.iconPath = [self iconPathForApp:folder info:info];
            app.multitaskSpecified = [lc[@"MultitaskSpecified"] integerValue];
            app.classicOnly = [lc[@"classicMode"] boolValue];
            app.sharedApp = ![root hasSuffix:@"Documents/Applications"] ||
                [root containsString:@"LiveContainer/Applications"];
            // Private root is scanned first and LC resolves private
            // first; a shared same-name copy must not replace it.
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [list addObject:app];
        }
    }
    [list sortUsingComparator:^NSComparisonResult(LCDockApp *a, LCDockApp *b) {
        return [a.title localizedStandardCompare:b.title];
    }];
    return list;
}

// Heavy file/plist/icon-path scan off the main thread: with ~87 apps
// doing it inline on every install/timer tick froze/blacked the UI.
- (void)scanAppsAsync:(void (^)(BOOL changed))done {
    if (self.scanning) { if (done) done(NO); return; }
    self.scanning = YES;
    NSArray *before = [self.apps valueForKey:@"folderName"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<LCDockApp *> *list = [self scanAppsList];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.scanning = NO;
            self.apps = list;
            BOOL changed = ![before isEqualToArray:[list valueForKey:@"folderName"]];
            if (done) done(changed);
        });
    });
}

#pragma mark - Multitask (host process)

- (Class)hostClass:(NSString *)name {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    id hit = cache[name];
    if (hit) return hit == NSNull.null ? nil : hit;
    Class c = NSClassFromString(name);
    if (!c) c = NSClassFromString([@"LiveContainerSwiftUI." stringByAppendingString:name]);
    if (!c) {
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        NSString *suffix = [@"." stringByAppendingString:name];
        for (unsigned int i = 0; i < count; i++) {
            NSString *n = NSStringFromClass(classes[i]);
            if ([n isEqualToString:name] || [n hasSuffix:suffix]) { c = classes[i]; break; }
        }
        free(classes);
    }
    cache[name] = c ? (id)c : (id)NSNull.null;
    return c;
}

- (BOOL)isHostProcess {
    // Rewrite: guestAppInfo is the reliable host signal (LCOrbit).
    // LC_HOME_PATH/HOME comparison misread some host/guest states and
    // sent taps into the guest-request path with nobody listening.
    SEL guestSel = NSSelectorFromString(@"guestAppInfo");
    if ([NSUserDefaults respondsToSelector:guestSel]) {
        id guest = ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, guestSel);
        if (guest) return NO;
        SEL mainSel = NSSelectorFromString(@"lcMainBundle");
        id hostBundle = [NSUserDefaults respondsToSelector:mainSel]
            ? ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, mainSel) : nil;
        SEL liveSel = NSSelectorFromString(@"isLiveProcess");
        BOOL live = [NSUserDefaults respondsToSelector:liveSel] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, liveSel);
        if ([hostBundle isKindOfClass:NSBundle.class] &&
            [[hostBundle bundlePath] isEqualToString:NSBundle.mainBundle.bundlePath])
            return !live;
    }
    const char *raw = getenv("LC_HOME_PATH");
    if (raw && raw[0] &&
        ![NSHomeDirectory() isEqualToString:[NSString stringWithUTF8String:raw]])
        return NO;
    return [self hostClass:@"LCUtils"] != nil;
}

- (BOOL)callBool:(id)target selectors:(NSArray<NSString *> *)names arg:(id)arg {
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        if (![target respondsToSelector:sel]) continue;
        // Only 0/1-arg BOOL selectors are ever called through here;
        // verify the real signature instead of trusting the name, a
        // mismatched objc_msgSend cast is a hard crash.
        NSUInteger colons = [[name componentsSeparatedByString:@":"] count] - 1;
        if (colons > 1) continue;
        Method m = class_isMetaClass(object_getClass(target)) ||
                   [target isKindOfClass:NSObject.class] == NO
            ? class_getClassMethod((Class)target, sel)
            : class_getInstanceMethod(object_getClass(target), sel);
        if (!m) m = class_getInstanceMethod(object_getClass(target), sel);
        const char *enc = m ? method_getTypeEncoding(m) : NULL;
        if (!enc || (enc[0] != 'B' && enc[0] != 'c')) continue;
        if (colons == 1 && !strchr(enc, '@')) continue;
        @try {
            if (colons == 1)
                return ((BOOL (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
            return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
        } @catch (NSException *e) {
            LCDLog(@"callBool %@ exception %@", name, e.reason ?: e.name);
            return NO;
        }
    }
    return NO;
}

- (BOOL)isMultitasking {
    Class mgr = [self hostClass:@"MultitaskManager"];
    return mgr && [self callBool:mgr selectors:@[@"isMultitasking"] arg:nil];
}

- (BOOL)isContainerRunning:(NSString *)uuid {
    if (!uuid.length) return NO;
    Class mgr = [self hostClass:@"MultitaskManager"];
    return mgr && [self callBool:mgr
                       selectors:@[@"isUsingWithContainer:", @"isUsingContainer:"]
                             arg:uuid];
}

// Collect DecoratedAppSceneViewController (virtual multitask windows) in host.
- (void)collectDecorated:(UIViewController *)vc into:(NSMutableArray *)out
                    seen:(NSMutableSet *)seen {
    if (!vc || seen.count > 500 || [seen containsObject:vc]) return;
    [seen addObject:vc];
    NSString *cls = NSStringFromClass(vc.class);
    if ([cls containsString:@"DecoratedAppSceneViewController"]) [out addObject:vc];
    for (UIViewController *child in vc.childViewControllers)
        [self collectDecorated:child into:out seen:seen];
    if (vc.presentedViewController)
        [self collectDecorated:vc.presentedViewController into:out seen:seen];
}


// Running set shared host -> guest: only the host knows every
// multitask window, so a guest dock could not tell the previous
// app was still running and showed no x on it after switching.
- (void)refreshRunningSet { [self refreshRunningSetForced:NO]; }
- (void)refreshRunningSetForced:(BOOL)forced {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!forced && now - self.lastRunningRefresh < 0.5) return;
    self.lastRunningRefresh = now;
    // Apps just closed by x: LC's registry/window list can keep
    // reporting them for a while, which left the x sitting on the
    // icon after the app was gone (owner 2026-12-24). Suppress
    // them here (and in isAppRunning) until relaunched or 120s pass.
    for (NSString *uuid in [self.closedUUIDs.allKeys copy])
        if (now - self.closedUUIDs[uuid].doubleValue > 120)
            [self.closedUUIDs removeObjectForKey:uuid];
    if ([self isHostProcess]) {
        NSMutableSet<NSString *> *set = [NSMutableSet set];
        for (UIViewController *vc in [self decoratedWindows]) {
            NSString *uuid = [self decoratedUUID:vc];
            if (uuid.length) [set addObject:uuid];
        }
        for (LCDockApp *app in self.apps)
            if (app.uuid.length && [self isContainerRunning:app.uuid])
                [set addObject:app.uuid];
        // Native-window tasks (newer LC): registry is authoritative.
        Class winMgr = [self hostClass:@"MultitaskWindowManager"];
        SEL tasksSel = NSSelectorFromString(@"orbitRunningTasks");
        if (winMgr && [winMgr respondsToSelector:tasksSel]) {
            @try {
                id tasks = ((id (*)(id, SEL))objc_msgSend)(winMgr, tasksSel);
                if ([tasks isKindOfClass:NSArray.class])
                    for (id t in tasks)
                        // Closed tasks stay in the registry with
                        // running=NO; counting them kept the x on
                        // a closed app forever.
                        if ([t isKindOfClass:NSDictionary.class] &&
                            [t[@"running"] boolValue] &&
                            LCDStr(t[@"container"]).length)
                            [set addObject:t[@"container"]];
            } @catch (__unused NSException *e) {}
        }
        [set minusSet:[NSSet setWithArray:self.closedUUIDs.allKeys]];
        BOOL changed = ![set isEqualToSet:self.runningUUIDs ?: [NSSet set]];
        self.runningUUIDs = [set copy];
        // Forced refresh (close/launch) always republishes: a guest
        // dock holding the stale file kept showing the closed x.
        if (changed || forced)
            [@{@"uuids": set.allObjects, @"ts": @(now)}
                writeToFile:LCDRunningPath() atomically:YES];
    } else {
        // Single-task guest: only the current app is running
        // (isAppRunning matches it by bundle id). The host's shared
        // running file is stale once the host classic-launches a
        // guest, and trusting it left x badges on replaced apps.
        self.runningUUIDs = [NSSet set];
    }
}

- (BOOL)isAppRunning:(LCDockApp *)app {
    if (!app) return NO;
    if (app.uuid.length && self.closedUUIDs[app.uuid]) return NO;
    if (app.bundleId.length &&
        [app.bundleId isEqualToString:NSBundle.mainBundle.bundleIdentifier] &&
        ![self isHostProcess])
        return YES;
    return app.uuid.length && [self.runningUUIDs containsObject:app.uuid];
}

- (BOOL)isAppLaunching:(LCDockApp *)app {
    if (!app.uuid.length) return NO;
    NSNumber *at = self.launchingUUIDs[app.uuid];
    if (!at) return NO;
    if ([NSDate timeIntervalSinceReferenceDate] - at.doubleValue > 8) {
        [self.launchingUUIDs removeObjectForKey:app.uuid];
        return NO;
    }
    return YES;
}

- (NSDictionary *)nativeTaskForApp:(LCDockApp *)app {
    Class winMgr = [self hostClass:@"MultitaskWindowManager"];
    SEL q = NSSelectorFromString(@"orbitTaskForBundleId:dataUUID:");
    if (!winMgr || ![winMgr respondsToSelector:q] || !app.uuid.length) return nil;
    @try {
        id t = ((id (*)(id, SEL, id, id))objc_msgSend)(winMgr, q, app.folderName, app.uuid);
        return [t isKindOfClass:NSDictionary.class] ? t : nil;
    } @catch (__unused NSException *e) { return nil; }
}
- (BOOL)openExistingWindowForApp:(LCDockApp *)app {
    if (app.uuid.length && self.closedUUIDs[app.uuid]) return NO;
    // Rewrite: never trust openExistingAppWindow alone. It returns
    // YES for an incomplete/dead registry task, which swallowed
    // every later tap. Only a task LC reports running may switch.
    NSDictionary *task = [self nativeTaskForApp:app];
    if (![task[@"running"] boolValue]) return NO;
    NSString *folder = [[app.bundlePath stringByStandardizingPath]
                        stringByResolvingSymlinksInPath];
    NSString *taskFolder = [[LCDStr(task[@"folder"]) stringByStandardizingPath]
                            stringByResolvingSymlinksInPath];
    if (folder.length && taskFolder.length && ![folder isEqualToString:taskFolder])
        return NO;
    Class winMgr = [self hostClass:@"MultitaskWindowManager"];
    SEL act = NSSelectorFromString(@"orbitActivateTaskWithBundleId:dataUUID:");
    BOOL ok = winMgr && [winMgr respondsToSelector:act] &&
        ((BOOL (*)(id, SEL, id, id))objc_msgSend)(winMgr, act, app.folderName, app.uuid);
    if (ok) {
        // Native task scene takes the screen: hide this dock now,
        // before this process can be suspended with it visible.
        [self hideDockForHandover:@"activateNative"];
        LCDLog(@"activateNative %@ uuid=%@", app.folderName, app.uuid);
    }
    return ok;
}
- (BOOL)activateRunningWindowForApp:(LCDockApp *)app {
    return [self openExistingWindowForApp:app] ||
           [self bringVirtualWindowToFront:app];
}

- (void)scheduleRunningRefresh {
    for (NSNumber *delay in @[@0.4, @1.2, @2.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.lastRunningRefresh = 0;
            [self updateRunningIndicators];
            [self layoutDock];
        });
    }
}

- (NSArray *)decoratedWindows {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w == self.window) continue;
            [self collectDecorated:w.rootViewController into:out seen:seen];
        }
    }
    return out;
}

- (NSString *)decoratedUUID:(UIViewController *)vc {
    SEL sel = NSSelectorFromString(@"dataUUID");
    if ([vc respondsToSelector:sel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(vc, sel);
        if (LCDStr(v)) return v;
    }
    return nil;
}

- (BOOL)bringVirtualWindowToFront:(LCDockApp *)app {
    if (app.uuid.length && self.closedUUIDs[app.uuid]) return NO;
    for (UIViewController *vc in [self decoratedWindows]) {
        NSString *uuid = [self decoratedUUID:vc];
        BOOL match = (app.uuid.length && [uuid isEqualToString:app.uuid]);
        if (!match && !app.uuid.length) {
            id sceneVC = nil;
            SEL sel = NSSelectorFromString(@"appSceneVC");
            if ([vc respondsToSelector:sel])
                sceneVC = ((id (*)(id, SEL))objc_msgSend)(vc, sel);
            SEL bsel = NSSelectorFromString(@"bundleId");
            NSString *bid = (sceneVC && [sceneVC respondsToSelector:bsel])
                ? LCDStr(((id (*)(id, SEL))objc_msgSend)(sceneVC, bsel)) : nil;
            match = bid.length && [bid isEqualToString:app.bundleId];
        }
        if (!match) continue;
        // A dead/black decorated window must not claim success.
        id sceneVC2 = nil;
        SEL sceneSel = NSSelectorFromString(@"appSceneVC");
        if ([vc respondsToSelector:sceneSel])
            sceneVC2 = ((id (*)(id, SEL))objc_msgSend)(vc, sceneSel);
        SEL runSel = NSSelectorFromString(@"isAppRunning");
        id runner = sceneVC2 ?: vc;
        if ([runner respondsToSelector:runSel] &&
            !((BOOL (*)(id, SEL))objc_msgSend)(runner, runSel))
            return NO;
        UIView *view = vc.view;
        if (!view.superview) return NO; // detached window: do not claim success
        // Only unhide + raise. Scaling/animating the decorated
        // window fights LC's own window geometry and crashed on
        // rapid continuous switching.
        [view.layer removeAllAnimations];
        view.hidden = NO;
        view.alpha = 1;
        view.transform = CGAffineTransformIdentity;
        [view.superview bringSubviewToFront:view];
        if (uuid.length) self.lastOpenedUUID = uuid;
        LCDLog(@"bringVirtual %@ uuid=%@", app.folderName, uuid ?: @"");
        return YES;
    }
    return NO;
}

// Correct parent VC for a virtual multitask window: the VC that
// owns MultitaskDockManager.windowHostingView (Decorated init adds
// its view there first, so addChild must go to that same VC).
// LCUtils instead guesses anyObject.keyWindow.rootViewController,
// which was this dock's plain VC -> parent-mismatch exception.
- (UIViewController *)virtualWindowRootVC {
    Class mgr = [self hostClass:@"MultitaskDockManager"];
    SEL sharedSel = NSSelectorFromString(@"shared");
    if (mgr && [mgr respondsToSelector:sharedSel]) {
        @try {
            id dockMgr = ((id (*)(id, SEL))objc_msgSend)(mgr, sharedSel);
            SEL hostSel = NSSelectorFromString(@"windowHostingView");
            id hosting = (dockMgr && [dockMgr respondsToSelector:hostSel])
                ? ((id (*)(id, SEL))objc_msgSend)(dockMgr, hostSel) : nil;
            if ([hosting isKindOfClass:UIView.class]) {
                for (UIResponder *r = hosting; r; r = r.nextResponder)
                    if ([r isKindOfClass:UIViewController.class] &&
                        r != self.window.rootViewController)
                        return (UIViewController *)r;
            }
        } @catch (__unused NSException *e) {}
    }
    // Fallback: LC main window root (SwiftUI hosting), never dock.
    UIViewController *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.session.userInfo[@"LCNativeTaskToken"]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w == self.window || w.hidden || !w.rootViewController) continue;
            if (w.windowLevel != UIWindowLevelNormal) continue;
            NSString *cls = NSStringFromClass(w.rootViewController.class);
            if ([cls containsString:@"Hosting"] || [cls containsString:@"LCTab"])
                return w.rootViewController;
            if (!fallback) fallback = w.rootViewController;
        }
    }
    return fallback;
}

- (BOOL)launchVirtualWindowDirect:(LCDockApp *)app
                       completion:(void (^)(NSNumber *, NSError *))completion {
    Class decorated = [self hostClass:@"DecoratedAppSceneViewController"];
    SEL initSel = NSSelectorFromString(
        @"initWindowName:bundleId:dataUUID:rootVC:");
    UIViewController *rootVC = [self virtualWindowRootVC];
    if (!decorated || ![decorated instancesRespondToSelector:initSel] || !rootVC)
        return NO;
    // No LiveProcess extension: let LCUtils produce its proper error.
    Class utils = [self hostClass:@"LCUtils"];
    SEL lpSel = NSSelectorFromString(@"liveProcessBundleIdentifier");
    if (utils && [utils respondsToSelector:lpSel] &&
        !((id (*)(id, SEL))objc_msgSend)(utils, lpSel))
        return NO;
    LCDLog(@"launchVirtual direct parent-fix %@ uuid=%@ parent=%@",
           app.folderName, app.uuid, NSStringFromClass(rootVC.class));
    @try {
        id vc = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(
            [decorated alloc], initSel,
            app.title.length ? app.title : app.folderName,
            app.folderName, app.uuid, rootVC);
        if (!vc) return NO;
        SEL pidSel = NSSelectorFromString(@"setPidAvailableHandler:");
        if ([vc respondsToSelector:pidSel])
            ((void (*)(id, SEL, id))objc_msgSend)(vc, pidSel, completion);
        UIView *view = ((UIViewController *)vc).view;
        view.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
            UIViewAutoresizingFlexibleLeftMargin |
            UIViewAutoresizingFlexibleRightMargin |
            UIViewAutoresizingFlexibleBottomMargin;
        if (rootVC.view) view.center = rootVC.view.center;
        return YES;
    } @catch (NSException *e) {
        LCDLog(@"launchVirtual direct %@ exception %@",
               app.folderName, e.reason ?: e.name);
        return NO;
    }
}

- (BOOL)launchMultitaskApp:(LCDockApp *)app {
    return [self launchMultitaskApp:app signedRetry:NO];
}
- (BOOL)launchMultitaskApp:(LCDockApp *)app signedRetry:(BOOL)signedRetry {
    if (![self isHostProcess] || !app.uuid.length || !app.folderName.length)
        return NO;
    if (self.closedUUIDs[app.uuid]) {
        LCDLog(@"launchMultitask aborted closed %@", app.folderName);
        return NO;
    }
    [self ensureFullscreenFront]; // maximized default before window exists
    if ([self activateRunningWindowForApp:app]) return YES;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if ([self isAppLaunching:app]) {
        LCDLog(@"launchMultitask %@ already launching", app.folderName);
        return YES;
    }
    Class utils = [self hostClass:@"LCUtils"];
    SEL launch = NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
    if (!utils || ![utils respondsToSelector:launch]) return NO;
    self.lastLaunchAt = now;
    self.launchingUUIDs[app.uuid] = @(now);
    NSString *uuid = app.uuid;
    NSString *folder = app.folderName;
    NSTimeInterval launchStamp = now;
    void (^completion)(NSNumber *, NSError *) = ^(NSNumber *pid, NSError *error) {
        LCDLog(@"multitask launch %@ pid=%@ error=%@", folder, pid, error);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSNumber *cur = self.launchingUUIDs[uuid];
            if (cur && fabs(cur.doubleValue - launchStamp) < 0.001)
                [self.launchingUUIDs removeObjectForKey:uuid];
            [self refreshRunningSetForced:YES];
            [self updateRunningIndicators];
            if (self.closedUUIDs[uuid]) {
                LCDLog(@"launch aborted closed %@ (no retry/fallback)", folder);
                return;
            }
            if (!error) {
                for (NSNumber *delay in @[@0.1, @0.6, @1.5])
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{
                        [self ensureFullscreenFront];
                    });
                return;
            }
            if ([self activateRunningWindowForApp:app]) return;
            BOOL others = [self isMultitasking] || [self decoratedWindows].count ||
                          [self runningUUIDs].count;
            // Sign-first already ran before this launch. One more
            // check/sign+retry covers a signature invalidated by the
            // failed attempt; never loop beyond that.
            if (!signedRetry) {
                LCDLog(@"multitask launch %@ error, sign+retry once", folder);
                [self signIfNeeded:app then:^(BOOL success, NSString *errorInfo) {
                    LCDLog(@"multitask launch %@ retry sign success=%d error=%@",
                           folder, success, errorInfo ?: @"");
                    if (success && !self.closedUUIDs[uuid] &&
                        ![self activateRunningWindowForApp:app])
                        [self launchMultitaskApp:app signedRetry:YES];
                }];
                return;
            }
            if (!others) {
                LCDLog(@"multitask launch %@ error alone, classic fallback", folder);
                [self launchClassicApp:app];
            } else {
                LCDLog(@"multitask launch %@ error, others running, no classic", folder);
            }
        });
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSNumber *cur = self.launchingUUIDs[uuid];
        if (!cur || fabs(cur.doubleValue - launchStamp) > 0.001) return;
        [self.launchingUUIDs removeObjectForKey:uuid];
        [self refreshRunningSetForced:YES];
        [self updateRunningIndicators];
        LCDLog(@"multitask launch %@ watchdog clear only", folder);
    });
    // Native-window mode: call the registry directly with the exact
    // relative bundle path + container (LCOrbit route). This avoids
    // stale selected/selectedContainer defaults deciding the launch.
    NSUserDefaults *shared = nil;
    SEL sharedSel = NSSelectorFromString(@"lcSharedDefaults");
    if ([NSUserDefaults respondsToSelector:sharedSel])
        shared = ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, sharedSel);
    Class winMgr = [self hostClass:@"MultitaskWindowManager"];
    SEL orbitOpen = NSSelectorFromString(
        @"orbitOpenAppWindowWithDisplayName:bundleId:dataUUID:completionHandler:");
    if ([shared integerForKey:@"LCMultitaskMode"] == 1 && winMgr &&
        [winMgr respondsToSelector:orbitOpen]) {
        LCDLog(@"launchNative rewrite %@ uuid=%@", folder, uuid);
        [self hideDockForHandover:@"launchNative"];
        @try {
            ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(
                winMgr, orbitOpen, app.title.length ? app.title : folder,
                folder, uuid, completion);
            return YES;
        } @catch (NSException *e) {
            LCDLog(@"launchNative %@ exception %@", folder, e.reason ?: e.name);
            [self.launchingUUIDs removeObjectForKey:uuid];
            return NO;
        }
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:NO forKey:@"LCOpenSideStore"];
    [d removeObjectForKey:@"launchAppUrlScheme"];
    [d setObject:folder forKey:@"selected"];
    [d setObject:uuid forKey:@"selectedContainer"];
    [d synchronize];
    LCDLog(@"launchMultitask rewrite %@ uuid=%@", folder, uuid);
    // Direct virtual-window creation with the true parent VC;
    // LCUtils' anyObject.keyWindow guess caused the parent crash.
    if ([self launchVirtualWindowDirect:app completion:completion]) {
        if ([[d stringForKey:@"selected"] isEqualToString:folder] &&
            [[d stringForKey:@"selectedContainer"] isEqualToString:uuid]) {
            [d removeObjectForKey:@"selected"];
            [d removeObjectForKey:@"selectedContainer"];
        }
        return YES;
    }
    // Fallback only: make LC's main window key first so LCUtils
    // cannot pick this dock window as the parent.
    UIViewController *lcRoot = [self virtualWindowRootVC];
    if (lcRoot.view.window && !lcRoot.view.window.isKeyWindow)
        [lcRoot.view.window makeKeyWindow];
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(utils, launch,
                                                  app.title.length ? app.title : folder,
                                                  completion);
    } @catch (NSException *e) {
        LCDLog(@"launchMultitask %@ exception %@", folder, e.reason ?: e.name);
        [self.launchingUUIDs removeObjectForKey:uuid];
        return NO;
    }
    if ([[d stringForKey:@"selected"] isEqualToString:folder] &&
        [[d stringForKey:@"selectedContainer"] isEqualToString:uuid]) {
        [d removeObjectForKey:@"selected"];
        [d removeObjectForKey:@"selectedContainer"];
    }
    return YES;
}

#pragma mark - Launch

// Apps never opened from LC have no container yet (LCDataUUID and
// LCContainers both empty); LC bootstrap then fails with
// "Container not found!". Create the default container the same way
// LCAppModel.runApp does, and remember it if the plist is not writable
// from this process so the same container is reused next time.
- (void)ensureContainer:(LCDockApp *)app {
    if (app.uuid.length || !app.bundlePath.length || !app.rootPath.length) return;
    NSString *plistPath = [app.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *lc = [NSMutableDictionary dictionaryWithContentsOfFile:plistPath];
    if ([lc isKindOfClass:NSMutableDictionary.class]) {
        NSString *uuid = LCDStr(lc[@"LCDataUUID"]);
        if (!uuid.length) {
            for (id c in ([lc[@"LCContainers"] isKindOfClass:NSArray.class]
                          ? lc[@"LCContainers"] : @[]))
                if ([c isKindOfClass:NSDictionary.class] &&
                    LCDStr(c[@"folderName"]).length) { uuid = c[@"folderName"]; break; }
        }
        if (uuid.length) { app.uuid = uuid; return; }
    } else {
        lc = [NSMutableDictionary dictionary];
    }
    NSString *key = [@"LCDock.container." stringByAppendingString:
                     app.folderName.lowercaseString];
    NSString *uuid = [LCDDefaults() stringForKey:key];
    if (!uuid.length) uuid = NSUUID.UUID.UUIDString;
    lc[@"LCDataUUID"] = uuid;
    lc[@"LCContainers"] = @[@{@"folderName": uuid, @"name": uuid}];
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:lc format:NSPropertyListBinaryFormat_v1_0
                     options:0 error:nil];
    BOOL wrote = data && [data writeToFile:plistPath atomically:YES];
    if (!wrote) [LCDDefaults() setObject:uuid forKey:key];
    // Data folder + LCContainerInfo.plist, like makeLCContainerInfoPlist.
    NSString *base = app.rootPath.stringByDeletingLastPathComponent;
    NSString *dataDir = [[base stringByAppendingPathComponent:@"Data/Application"]
                         stringByAppendingPathComponent:uuid];
    [NSFileManager.defaultManager createDirectoryAtPath:dataDir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *infoPath = [dataDir stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    if (![NSFileManager.defaultManager fileExistsAtPath:infoPath]) {
        NSDictionary *info = @{@"appIdentifier": app.bundleId ?: @"",
                               @"name": uuid, @"keychainGroupId": @0,
                               @"isolateAppGroup": @NO,
                               @"spoofIdentifierForVendor": @NO};
        NSData *idata = [NSPropertyListSerialization
            dataWithPropertyList:info format:NSPropertyListBinaryFormat_v1_0
                         options:0 error:nil];
        [idata writeToFile:infoPath atomically:YES];
    }
    app.uuid = uuid;
}

- (void)launchClassicApp:(LCDockApp *)app {
    LCDLog(@"single-task launch %@ uuid=%@ host=%d",
           app.folderName, app.uuid ?: @"", [self isHostProcess]);
    // Classic guest replaces the host UI: hide this dock now,
    // before this process is suspended with it still composited.
    [self hideDockForHandover:@"launchClassic"];
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL launch = NSSelectorFromString(@"launchToGuestAppWithURL:");
    if (!utils || ![utils respondsToSelector:launch]) return;
    NSString *scheme = nil;
    SEL schemeSel = NSSelectorFromString(@"lcAppUrlScheme");
    if ([NSUserDefaults respondsToSelector:schemeSel])
        scheme = LCDStr(((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, schemeSel));
    if (!scheme.length) scheme = @"livecontainer";
    NSURLComponents *url = [NSURLComponents new];
    url.scheme = scheme;
    url.host = @"livecontainer-launch";
    NSMutableArray *items = [NSMutableArray arrayWithObject:
        [NSURLQueryItem queryItemWithName:@"bundle-name" value:app.folderName]];
    if (app.uuid.length)
        [items addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:app.uuid]];
    url.queryItems = items;
    if (url.URL) ((BOOL (*)(id, SEL, NSURL *))objc_msgSend)(utils, launch, url.URL);
}

// Dock launches bypass LCAppModel.runApp, which is where LC checks
// and repairs the guest signature. Launching first and signing only
// after an error is too late: LC has already shown the dlopen
// errno=85 (code signature invalid) dialog and left a dead window.
// Always run LC's own check first. forceSign:NO signs only when
// checkCodeSignature fails, so valid apps continue immediately and
// invalid apps are signed before any window/classic launch starts.
- (void)signIfNeeded:(LCDockApp *)app
                then:(void (^)(BOOL success, NSString *errorInfo))then {
    if (!then) return;
    // A guest request should carry the exact path, but rebuild it
    // from LC's real roots if an older/stale request did not.
    if (!app.bundlePath.length ||
        ![NSFileManager.defaultManager fileExistsAtPath:app.bundlePath]) {
        for (NSString *root in [self appRoots]) {
            NSString *candidate = [root stringByAppendingPathComponent:
                                   app.folderName ?: @""];
            if ([NSFileManager.defaultManager fileExistsAtPath:candidate]) {
                app.bundlePath = candidate;
                app.rootPath = root;
                break;
            }
        }
    }

    // Sign cache: an app already signed/verified with an unchanged
    // executable skips the check, so switching is instant.
    NSString *execName = nil;
    NSDictionary *infoPlist = [NSDictionary dictionaryWithContentsOfFile:
        [app.bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    execName = LCDStr(infoPlist[@"CFBundleExecutable"]);
    NSString *execPath = execName.length
        ? [app.bundlePath stringByAppendingPathComponent:execName] : nil;
    NSDate *execMtime = execPath.length
        ? [NSFileManager.defaultManager attributesOfItemAtPath:execPath error:nil][NSFileModificationDate]
        : nil;
    NSString *cachePath = LCDSharedPaths(@"LCDock-signed.plist").firstObject;
    NSMutableDictionary *signCache = cachePath.length
        ? [[NSDictionary dictionaryWithContentsOfFile:cachePath] mutableCopy]
        : nil;
    if (!signCache) signCache = [NSMutableDictionary dictionary];
    NSString *cacheKey = app.folderName ?: @"";
    if (execMtime && cacheKey.length &&
        fabs([signCache[cacheKey] doubleValue] -
             execMtime.timeIntervalSinceReferenceDate) < 1) {
        LCDLog(@"sign-cache hit %@", app.folderName);
        then(YES, nil);
        return;
    }
    Class infoCls = [self hostClass:@"LCAppInfo"];
    SEL initSel = NSSelectorFromString(@"initWithBundlePath:");
    SEL patchSel = NSSelectorFromString(
        @"patchExecAndSignIfNeedWithCompletionHandler:progressHandler:forceSign:");
    if (!infoCls || ![infoCls instancesRespondToSelector:initSel] ||
        ![infoCls instancesRespondToSelector:patchSel] ||
        !app.bundlePath.length ||
        ![NSFileManager.defaultManager fileExistsAtPath:app.bundlePath]) {
        // Do not block already-valid apps on an LC variant that does
        // not expose LCAppInfo; the launch log makes this visible.
        LCDLog(@"sign-first unavailable %@ path=%@ class=%@",
               app.folderName, app.bundlePath ?: @"",
               infoCls ? NSStringFromClass(infoCls) : @"nil");
        then(NO, @"sign unavailable");
        return;
    }
    __block id appInfo = LCDLiveAppInfoForPath(app.bundlePath);
    LCDLog(@"live-sign %@ liveInfo=%d", app.folderName, appInfo != nil);
    @try {
        if (!appInfo)
            appInfo = ((id (*)(id, SEL, id))objc_msgSend)(
                [infoCls alloc], initSel, app.bundlePath);
        SEL sharedSel = NSSelectorFromString(@"setIsShared:");
        if (appInfo && [appInfo respondsToSelector:sharedSel])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(
                appInfo, sharedSel, app.sharedApp);
    } @catch (NSException *e) {
        LCDLog(@"sign-first init %@ exception %@",
               app.folderName, e.reason ?: e.name);
    }
    if (!appInfo) { then(NO, @"sign unavailable"); return; }
    __block BOOL proceeded = NO;
    void (^proceed)(BOOL, NSString *) = ^(BOOL success, NSString *errorInfo) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (proceeded) return;
            proceeded = YES;
            appInfo = nil;
            then(success, errorInfo);
        });
    };
    // Signing a large invalid app can take a while. Never launch
    // while it may still be replacing/signing the executable; only
    // give up (without launching) after a generous timeout.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!proceeded)
            LCDLog(@"sign-first %@ timeout, not launching", app.folderName);
        proceed(NO, @"sign timeout");
    });
    LCDLog(@"live-sign check %@ path=%@", app.folderName, app.bundlePath);
    __block BOOL loggedProgress = NO;
    @try {
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
            appInfo, patchSel,
            ^(BOOL success, NSString *errorInfo) {
                LCDLog(@"sign-first done %@ success=%d error=%@",
                       app.folderName, success, errorInfo ?: @"");
                if (success && execMtime && cacheKey.length && cachePath.length) {
                    NSDate *fresh = [NSFileManager.defaultManager
                        attributesOfItemAtPath:execPath error:nil][NSFileModificationDate];
                    signCache[cacheKey] = @((fresh ?: execMtime).timeIntervalSinceReferenceDate);
                    [signCache writeToFile:cachePath atomically:YES];
                }
                proceed(success, errorInfo);
            },
            ^(NSProgress *progress) {
                if (progress && !loggedProgress) {
                    loggedProgress = YES;
                    LCDLog(@"sign-first signing %@ fraction=%.3f",
                           app.folderName, progress.fractionCompleted);
                }
            },
            NO); // live LCAppInfo, sign only if invalid
    } @catch (NSException *e) {
        LCDLog(@"sign-first %@ exception %@",
               app.folderName, e.reason ?: e.name);
        proceed(NO, e.reason ?: e.name);
    }
}


- (NSString *)sendRequestForApp:(LCDockApp *)app action:(NSString *)action {
    NSString *nonce = NSUUID.UUID.UUIDString;
    NSMutableDictionary *req = [NSMutableDictionary dictionary];
    req[@"action"] = action ?: @"launch";
    req[@"nonce"] = nonce;
    req[@"ts"] = @([NSDate timeIntervalSinceReferenceDate]);
    if (app) {
        req[@"folderName"] = app.folderName ?: @"";
        req[@"title"] = app.title ?: @"";
        req[@"bundleId"] = app.bundleId ?: @"";
        req[@"uuid"] = app.uuid ?: @"";
        req[@"bundlePath"] = app.bundlePath ?: @"";
        req[@"rootPath"] = app.rootPath ?: @"";
        req[@"multitaskSpecified"] = @(app.multitaskSpecified);
        req[@"classicOnly"] = @(app.classicOnly);
        req[@"sharedApp"] = @(app.sharedApp);
    }
    if (![req writeToFile:LCDRequestPath() atomically:YES]) return nil;
    LCDPostRequestNotification();
    return nonce;
}

- (BOOL)requestStillPending:(NSString *)nonce {
    NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:LCDRequestPath()];
    return [LCDStr(req[@"nonce"]) isEqualToString:nonce];
}

// Host side: claim the request file atomically (rename) so it runs
// exactly once, then dispatch. Also called on host start/install so
// a request left by a classic guest (no host alive to hear the
// Darwin post) is honoured when the host UI comes back.
- (void)processLaunchRequest {
    if (![self isHostProcess]) return;
    NSString *claim = [LCDRequestPath() stringByAppendingFormat:@".claim-%@",
                       NSUUID.UUID.UUIDString];
    if (![NSFileManager.defaultManager moveItemAtPath:LCDRequestPath()
                                               toPath:claim error:nil])
        return;
    NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:claim];
    [NSFileManager.defaultManager removeItemAtPath:claim error:nil];
    if (![req isKindOfClass:NSDictionary.class]) return;
    double ts = [req[@"ts"] doubleValue];
    if (ts > 0 && [NSDate timeIntervalSinceReferenceDate] - ts > 180) return;
    NSString *action = LCDStr(req[@"action"]) ?: @"launch";
    LCDLog(@"host request %@ %@", action, LCDStr(req[@"folderName"]));
    if ([action isEqualToString:@"home"]) { [self goHome]; return; }
    LCDockApp *app = [LCDockApp new];
    app.folderName = LCDStr(req[@"folderName"]) ?: @"";
    app.title = LCDStr(req[@"title"]) ?: app.folderName;
    app.bundleId = LCDStr(req[@"bundleId"]) ?: @"";
    app.uuid = LCDStr(req[@"uuid"]) ?: @"";
    app.bundlePath = LCDStr(req[@"bundlePath"]) ?: @"";
    app.rootPath = LCDStr(req[@"rootPath"]) ?: @"";
    app.multitaskSpecified = [req[@"multitaskSpecified"] integerValue];
    app.classicOnly = [req[@"classicOnly"] boolValue];
    app.sharedApp = [req[@"sharedApp"] boolValue];
    if (!app.folderName.length) return;
    if ([action isEqualToString:@"close"]) {
        BOOL closed = [self closeApp:app];
        LCDLog(@"host close %@ closed=%d", app.folderName, closed);
        [self scheduleRunningRefresh];
        // Closing the last running app must land on LC home, not
        // leave the dead guest scene/window in front (owner
        // 2026-12-24: last x did not return home). Even if LC's
        // close API refused, home is the expected landing place.
        [self returnHomeIfLastClosed:app];
        return;
    }
    // A launch/switch request written before the user x-closed this
    // app (left unclaimed in the file, claimed on host install or by
    // the 60s timer) must not relaunch it: the closed app "came back
    // by itself" (owner 2026-12-24).
    if (![action isEqualToString:@"close"]) {
        NSNumber *closedAt = LCDStr(req[@"uuid"]).length
            ? self.closedUUIDs[req[@"uuid"]] : nil;
        if (closedAt && ts > 0 && ts <= closedAt.doubleValue) {
            LCDLog(@"stale %@ request dropped %@ (closed after it was sent)",
                   action, LCDStr(req[@"folderName"]));
            return;
        }
    }
    if ([action isEqualToString:@"switch"]) {
        // Single-task: mid-slide window switching is gone (it only
        // ever brought multitask windows forward). Sliding now
        // launches the app under the finger on release, classic.
        LCDLog(@"single-task switch request ignored %@", app.folderName);
        return;
    }
    [self launchApp:app];
    [self collapseDock];
    [self scheduleRunningRefresh];
}

- (void)launchSignedApp:(LCDockApp *)app {
    if (![self isHostProcess]) {
        // Single-task guest: no host to sign for us, and the classic
        // URL launch skips LC's signature check, so sign here first.
        // signIfNeeded degrades to launch-anyway when LCAppInfo is
        // not exposed in this process.
        [self signIfNeeded:app then:^(BOOL success, NSString *errorInfo) {
            if (app.uuid.length && self.closedUUIDs[app.uuid]) {
                LCDLog(@"launch aborted closed %@ (guest signing)",
                       app.folderName);
                return;
            }
            if (!success)
                LCDLog(@"guest-sign-fallback %@ error=%@, launching anyway",
                       app.folderName, errorInfo ?: @"");
            [self launchClassicApp:app];
        }];
        return;
    }
    // Single-task: never shortcut to an existing multitask window;
    // sign-first, then classic-launch replaces the previous app.
    NSString *signKey = app.uuid.length ? app.uuid
                                        : app.folderName.lowercaseString;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSNumber *signingAt = signKey.length ? self.signingUUIDs[signKey] : nil;
    if (signingAt && now - signingAt.doubleValue < 190) {
        LCDLog(@"sign-first %@ already signing, skip duplicate tap",
               app.folderName);
        return;
    }
    if (signKey.length) self.signingUUIDs[signKey] = @(now);
    [self signIfNeeded:app then:^(BOOL success, NSString *errorInfo) {
        if (signKey.length) [self.signingUUIDs removeObjectForKey:signKey];
        if (app.uuid.length && self.closedUUIDs[app.uuid]) {
            LCDLog(@"launch aborted closed %@ after signing", app.folderName);
            [self scheduleRunningRefresh];
            return;
        }
        if (!success) {
            // Launching now would only reproduce errno=85. Leave the
            // exact signing error in LCDock.log instead.
            LCDLog(@"sign-first %@ failed, not launching error=%@",
                   app.folderName, errorInfo ?: @"");
            [self scheduleRunningRefresh];
            return;
        }
        [self launchAfterSigning:app];
        [self scheduleRunningRefresh];
    }];
}

// Single-task mode (owner 2026-12-24 19:43 "改成单任务"): after
// sign-first, every Dock launch goes classic and replaces whatever
// was open. No multitask window is opened or kept alive, whatever
// the app's MultitaskSpecified setting or other running apps say.
- (void)launchAfterSigning:(LCDockApp *)app {
    LCDLog(@"single-task launch after signing %@ host=%d",
           app.folderName, [self isHostProcess]);
    [self launchClassicApp:app];
}

- (void)launchApp:(LCDockApp *)app {
  @try {
    if (!app || !app.folderName.length) return;
    if (![self isHostProcess] && app.bundleId.length &&
        [app.bundleId isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        LCDLog(@"launch %@ is current app, skip", app.folderName);
        return;
    }
    [self ensureContainer:app];
    if (app.uuid.length) {
        self.lastOpenedUUID = app.uuid;
        [self.closedUUIDs removeObjectForKey:app.uuid]; // relaunched
    }
    LCDLog(@"single-task launch request %@ uuid=%@ host=%d", app.folderName,
           app.uuid ?: @"", [self isHostProcess]);
    if (![self isHostProcess]) {
        NSString *nonce = [self sendRequestForApp:app action:@"launch"];
        BOOL inAppex = [(NSBundle.mainBundle.executablePath ?: @"")
                        containsString:@".appex/"];
        if (nonce && !inAppex) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if ([self requestStillPending:nonce])
                    LCDPostRequestNotification();
            });
            // Single-task fallback: in a classic guest no host is
            // listening, so waiting seconds only makes switching
            // feel stuck. A live host claims (renames) the request
            // almost immediately for sign-first; if it is still
            // pending after 0.2s, open the target directly classic,
            // replacing this app. Remove the request first so the
            // host cannot double-launch it later.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if ([self requestStillPending:nonce]) {
                    [NSFileManager.defaultManager
                        removeItemAtPath:LCDRequestPath() error:nil];
                    if (app.uuid.length && self.closedUUIDs[app.uuid]) {
                        LCDLog(@"launch aborted closed %@ (guest fallback)",
                               app.folderName);
                        return;
                    }
                    LCDLog(@"single-task guest direct classic %@", app.folderName);
                    [self launchSignedApp:app]; // sign-first, then classic
                }
            });
        } else if (!nonce) {
            [self launchSignedApp:app]; // sign-first, then classic
        }
        [self scheduleRunningRefresh];
        return;
    }
    [self refreshRunningSetForced:YES];
    [self launchSignedApp:app];
    [self scheduleRunningRefresh];
  } @catch (NSException *e) {
    LCDLog(@"launchApp exception %@", e.reason ?: e.name);
  }
}

- (void)goHome {
    [self collapseDock]; // return home: bead only (owner 2026-12-25)
    if (![self isHostProcess]) {
        // Multitask guest: host minimizes windows, app stays alive.
        NSString *nonce = [self sendRequestForApp:nil action:@"home"];
        BOOL inAppex = [(NSBundle.mainBundle.executablePath ?: @"")
                        containsString:@".appex/"];
        if (nonce && !inAppex) {
            // Classic guest: no host listening, do not wait.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if ([self requestStillPending:nonce]) {
                    [NSFileManager.defaultManager
                        removeItemAtPath:LCDRequestPath() error:nil];
                    LCDLog(@"single-task guest direct home");
                    [self goHomeClassic];
                }
            });
        }
        return;
    }
    [self goHomeClassic];
}

- (void)goHomeClassic {
    if ([self isHostProcess] && ([self isMultitasking] || [self decoratedWindows].count)) {
        // Minimize virtual windows instead of restarting host process.
        BOOL did = NO;
        for (UIViewController *vc in [self decoratedWindows]) {
            SEL sel = NSSelectorFromString(@"minimizeWindow");
            if (!vc.view.hidden && [vc respondsToSelector:sel]) {
                ((void (*)(id, SEL))objc_msgSend)(vc, sel);
                did = YES;
            }
        }
        if (did) return;
        // Native windows: activate the home/main scene.
        Class winMgr = [self hostClass:@"MultitaskWindowManager"];
        if (winMgr && [self callBool:winMgr selectors:@[@"orbitShowHome"] arg:nil]) return;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.session.userInfo[@"LCNativeTaskToken"]) continue;
            [UIApplication.sharedApplication requestSceneSessionActivation:scene.session
                                                              userActivity:nil
                                                                   options:nil
                                                              errorHandler:nil];
            return;
        }
        return;
    }
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL home = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (!utils || ![utils respondsToSelector:home]) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:@"ui" forKey:@"selected"];
    [d removeObjectForKey:@"selectedContainer"];
    [d setBool:NO forKey:@"LCOpenSideStore"];
    ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(utils, home, 0);
}

#pragma mark - UI

- (UIWindowScene *)foregroundScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        BOOL isTaskScene = ws.session.userInfo[@"LCNativeTaskToken"] != nil;
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            // Host dock belongs on the LC home scene, never inside a
            // native task scene (the guest dock lives there).
            if (!isTaskScene || ![self isHostProcess]) return ws;
            if (!fallback) fallback = ws;
        } else if (!fallback && !isTaskScene) {
            fallback = ws;
        }
    }
    return fallback;
}

// Pure decode, safe on a background queue (touches no shared state).
// Synchronous main-thread decode while paging was a visible hitch
// every time a new icon scrolled into view (owner 2026-12-24:
// paging not smooth), so paging loads icons asynchronously.
- (UIImage *)decodeIconAtPath:(NSString *)path {
    if (!path.length) return nil;
    UIImage *image = nil;
    @try {
        CGImageSourceRef src = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
        if (src) {
            NSDictionary *opts = @{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                   (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @96,
                                   (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES};
            CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
            if (thumb) { image = [UIImage imageWithCGImage:thumb]; CGImageRelease(thumb); }
            CFRelease(src);
        }
    } @catch (__unused NSException *e) { image = nil; }
    return image;
}

- (UIImage *)iconForApp:(LCDockApp *)app {
    if (!app.iconPath.length) return nil;
    UIImage *cached = self.iconCache[app.iconPath];
    if (cached) return cached;
    if (self.iconCache.count > 120) [self.iconCache removeAllObjects];
    UIImage *image = [self decodeIconAtPath:app.iconPath];
    if (image) self.iconCache[app.iconPath] = image;
    return image;
}

// Warm the cache for the pages around an offset, off the main
// thread, so paging into them never waits on disk decode.
- (void)prefetchIconsAroundOffset:(CGFloat)offset {
    CGFloat page = [self pageLength];
    NSInteger first = MAX(0, (NSInteger)floor((offset - page) / 49));
    NSInteger last = (NSInteger)ceil((offset + page * 2) / 49);
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSInteger i = first; i <= last && i < (NSInteger)self.apps.count; i++) {
        NSString *path = self.apps[i].iconPath;
        if (path.length && !self.iconCache[path] &&
            ![self.iconLoading containsObject:path]) {
            [self.iconLoading addObject:path];
            [paths addObject:path];
        }
    }
    if (!paths.count) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSString *path in paths) {
            UIImage *image = [self decodeIconAtPath:path];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.iconLoading removeObject:path];
                if (image) self.iconCache[path] = image;
            });
        }
    });
}

- (UIButton *)makeButtonWithImage:(UIImage *)image title:(NSString *)title tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = tag;
    b.layer.cornerRadius = 11;
    b.layer.masksToBounds = YES;
    b.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.18];
    if (image) {
        [b setImage:image forState:UIControlStateNormal];
        b.imageView.contentMode = UIViewContentModeScaleAspectFill;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
        b.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
    } else {
        [b setTitle:title.length ? [title substringToIndex:1] : @"?" forState:UIControlStateNormal];
        [b setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    }
    [b addTarget:self action:@selector(buttonTapped:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)rebuild {
    self.lastHiddenBucket = NSIntegerMin;
    self.lastPageText = nil;
    if (!self.dock) return;
    if (!self.scrollView) {
        self.scrollView = [[UIScrollView alloc] init];
        self.scrollView.backgroundColor = UIColor.clearColor;
        self.scrollView.scrollEnabled = NO;
        self.scrollView.showsVerticalScrollIndicator = NO;
        self.scrollView.showsHorizontalScrollIndicator = NO;
        self.scrollView.clipsToBounds = NO;
    }
    if (self.scrollView.superview != self.dock)
        [self.dock addSubview:self.scrollView];
    for (UIView *sub in [self.scrollView.subviews copy]) [sub removeFromSuperview];
    for (UIView *sub in [self.dock.subviews copy])
        if (sub != self.scrollView && sub != self.dockBG) [sub removeFromSuperview];
    [self.dock sendSubviewToBack:self.dockBG];
    [self.buttons removeAllObjects];
    NSString *currentBundle = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSInteger tag = 0;
    for (LCDockApp *app in self.apps) {
        // Lazy icons: decoding every app icon at once jetsams with many apps.
        UIImage *img = tag < 9 ? [self iconForApp:app] : nil;
        UIButton *b = [self makeButtonWithImage:img title:app.title tag:tag++];
        if ([app.bundleId isEqualToString:currentBundle]) {
            b.layer.borderWidth = 2;
            b.layer.borderColor = UIColor.systemBlueColor.CGColor;
        }
        // running/current dot (blue = running in multitask or current guest)
        [self refreshRunningSet];
        BOOL running = [self isAppRunning:app];
        if (running) {
            b.layer.borderWidth = 2;
            b.layer.borderColor = UIColor.systemBlueColor.CGColor;
        }
        // Single-task: no close badge (owner 2026-12-24).
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 5, 5)];
        dot.backgroundColor = running
            ? UIColor.systemBlueColor : [UIColor colorWithWhite:0.1 alpha:0.85];
        dot.layer.cornerRadius = 2.5;
        dot.tag = 9000;
        dot.userInteractionEnabled = NO;
        [self.scrollView addSubview:b];
        [self.scrollView addSubview:dot];
        [self.buttons addObject:b];
    }
    // Home button last.
    UIButton *home = [UIButton buttonWithType:UIButtonTypeCustom];
    home.tag = -1;
    home.layer.cornerRadius = 11;
    home.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
    UIImage *house = [UIImage systemImageNamed:@"house.fill"];
    [home setImage:house forState:UIControlStateNormal];
    home.tintColor = UIColor.blackColor;
    [home addTarget:self action:@selector(buttonTapped:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(homeLongPressed:)];
    lp.minimumPressDuration = 0.6;
    [home addGestureRecognizer:lp];
    [self.dock addSubview:home];
    [self.buttons addObject:home];
    [self layoutDock];
}

- (void)updateRunningIndicators {
    [self refreshRunningSet];
    NSMutableArray<UIView *> *dots = [NSMutableArray array];
    for (UIView *sub in self.scrollView.subviews)
        if (sub.tag == 9000) [dots addObject:sub];
    for (NSUInteger i = 0; i < self.apps.count && i < self.buttons.count; i++) {
        LCDockApp *app = self.apps[i];
        BOOL running = [self isAppRunning:app];
        UIButton *b = self.buttons[i];
        b.layer.borderWidth = running ? 2 : 0;
        b.layer.borderColor = UIColor.systemBlueColor.CGColor;
        if (i < dots.count)
            dots[i].backgroundColor = running ? UIColor.systemBlueColor
                                              : [UIColor colorWithWhite:0.1 alpha:0.85];
        UIView *x = [self.scrollView viewWithTag:9200 + (NSInteger)i];
        if (x) x.hidden = YES;
    }
}

// Tap-open pinning (owner 2026-12-24): when the bead is tapped
// open, running apps go to the front of the dock -- last opened
// first, then the other running apps, then everything else in
// its existing order -- and the scroll returns to the top/start
// so they are what is seen first.
- (void)pinRunningAppsToFront {
    if (!self.apps.count) return;
    [self refreshRunningSetForced:YES];
    NSMutableArray<LCDockApp *> *pinned = [NSMutableArray array];
    NSMutableArray<LCDockApp *> *rest = [NSMutableArray array];
    for (LCDockApp *app in self.apps)
        [([self isAppRunning:app] ? pinned : rest) addObject:app];
    if (!pinned.count) return;
    [pinned sortUsingComparator:^NSComparisonResult(LCDockApp *a, LCDockApp *b) {
        BOOL aLast = self.lastOpenedUUID.length &&
            [a.uuid isEqualToString:self.lastOpenedUUID];
        BOOL bLast = self.lastOpenedUUID.length &&
            [b.uuid isEqualToString:self.lastOpenedUUID];
        return aLast == bLast ? NSOrderedSame
                              : (aLast ? NSOrderedAscending : NSOrderedDescending);
    }];
    NSArray<LCDockApp *> *ordered = [pinned arrayByAddingObjectsFromArray:rest];
    if ([ordered isEqualToArray:self.apps]) {
        self.scrollView.contentOffset = CGPointZero;
        return;
    }
    self.apps = ordered;
    [self rebuild];
    self.scrollView.contentOffset = CGPointZero;
    LCDLog(@"pin-to-front on open: %lu running pinned",
           (unsigned long)pinned.count);
}

- (void)layoutDock {
    if (!self.window) return;
    CGRect bounds = self.window.bounds;
    if (!isfinite(bounds.size.width) || !isfinite(bounds.size.height) ||
        bounds.size.width < 50 || bounds.size.height < 50) return;
    if (!isfinite(self.centerXFrac)) self.centerXFrac = 0;
    if (!isfinite(self.centerYFrac)) self.centerYFrac = 0;
    CGFloat icon = 42, gap = 7, pad = 7, step = icon + gap;
    NSUInteger count = self.buttons.count;
    if (!count) { self.dock.hidden = YES; return; }
    NSUInteger appCount = count - 1;
    CGFloat thickness = icon + pad * 2;
    CGFloat contentLength = appCount ? appCount * icon + (appCount - 1) * gap : 0;
    // Video dock shows ~9 apps + home, never full-height/full-width.
    NSUInteger maxVisible = self.horizontal ? 8 : 9;
    CGFloat maxScroll = maxVisible * icon + (maxVisible - 1) * gap;
    CGFloat scrollLength = MIN(contentLength, maxScroll);
    CGFloat length = pad * 2 + scrollLength + gap + icon;
    CGSize size = self.horizontal ? CGSizeMake(length, thickness)
                                  : CGSizeMake(thickness, length);
    CGPoint center;
    if (self.centerXFrac > 0 && self.centerYFrac > 0) {
        center = CGPointMake(bounds.size.width * self.centerXFrac,
                             bounds.size.height * self.centerYFrac);
    } else if (self.horizontal) {
        center = CGPointMake(bounds.size.width / 2,
                             bounds.size.height - thickness / 2 - 26);
    } else {
        center = CGPointMake(self.onRight ? bounds.size.width - thickness / 2 - 4
                                          : thickness / 2 + 4,
                             bounds.size.height / 2);
    }
    // Not dragging: vertical dock is flush against the left/right edge
    // (0pt margin). Horizontal dock rests at its saved height: it can
    // be dragged up from the bottom and stays where it was dropped,
    // instead of being pinned flush to the bottom edge.
    CGFloat x, y;
    if (!self.draggingDock) {
        // In-place expand: dock stays flush to its edge and centred on
        // the bead position it was tapped at, not re-centred on screen.
        if (self.horizontal) {
            // Bottom dock snaps centred at the screenshot anchor,
            // above LC's tab bar; it does not rest where dropped.
            CGFloat anchorX = bounds.size.width / 2;
            CGFloat anchorY = LCDockBottomCenterY(bounds.size.height);
            x = MIN(MAX(0, anchorX - size.width / 2),
                    MAX(0, bounds.size.width - size.width));
            y = MIN(MAX(8, anchorY - size.height / 2),
                    MAX(8, bounds.size.height - size.height));
        } else {
            CGFloat anchorY = MIN(MAX(88, self.centerYFrac > 0
                ? bounds.size.height * self.centerYFrac : bounds.size.height / 2),
                MAX(88, bounds.size.height - 88));
            x = self.onRight ? bounds.size.width - size.width : 0;
            y = MIN(MAX(8, anchorY - size.height / 2),
                    MAX(8, bounds.size.height - size.height - 8));
        }
    } else {
        x = MIN(MAX(0, center.x - size.width / 2),
                MAX(0, bounds.size.width - size.width));
        y = MIN(MAX(0, center.y - size.height / 2),
                MAX(0, bounds.size.height - size.height));
    }
    // Reset the transform BEFORE setting frame: setting frame while the
    // collapsed 0.12 scale was applied divided bounds by the scale, so
    // dockBG (= dock.bounds) ballooned to half the screen of blur.
    self.dock.transform = CGAffineTransformIdentity;
    self.dock.frame = CGRectMake(x, y, size.width, size.height);
    self.dock.hidden = NO;
    self.window.dockExpanded = !self.collapsed;
    self.dock.alpha = self.collapsed ? 0 : 1;
    if (self.collapsed) {
        CGPoint beadC = self.horizontal
            ? CGPointMake(bounds.size.width / 2,
                          LCDockBottomCenterY(bounds.size.height))
            : CGPointMake(self.onRight ? bounds.size.width - 17 : 17,
                          MIN(MAX(88, self.centerYFrac > 0
                                  ? bounds.size.height * self.centerYFrac
                                  : bounds.size.height / 2),
                              MAX(88, bounds.size.height - 88)));
        CGFloat dx = beadC.x - CGRectGetMidX(self.dock.frame);
        CGFloat dy = beadC.y - CGRectGetMidY(self.dock.frame);
        self.dock.transform = CGAffineTransformMake(0.12, 0, 0, 0.12, dx, dy);
    } else {
        self.dock.transform = CGAffineTransformIdentity;
    }
    // Blur covers exactly the dock pill, never more.
    self.dockBG.frame = CGRectMake(0, 0, size.width, size.height);
    self.dockBG.layer.cornerRadius = 22;
    self.dockBG.layer.masksToBounds = YES;
    self.dock.layer.shadowColor = UIColor.blackColor.CGColor;
    self.dock.layer.shadowOpacity = 0.18;
    self.dock.layer.shadowRadius = 14;
    self.dock.layer.shadowOffset = CGSizeMake(0, 4);
    self.scrollView.frame = self.horizontal
        ? CGRectMake(pad, 0, scrollLength, thickness)
        : CGRectMake(0, pad, thickness, scrollLength);
    self.scrollView.contentSize = self.horizontal
        ? CGSizeMake(contentLength, thickness)
        : CGSizeMake(thickness, contentLength);
    CGFloat maxOffset = MAX(0, contentLength - scrollLength);
    CGPoint offset = self.scrollView.contentOffset;
    if (self.horizontal) { offset.x = MIN(MAX(0, offset.x), maxOffset); offset.y = 0; }
    else { offset.y = MIN(MAX(0, offset.y), maxOffset); offset.x = 0; }
    self.scrollView.contentOffset = offset;
    for (NSUInteger i = 0; i < count; i++) {
        UIButton *b = self.buttons[i];
        if (i < appCount) {
            CGFloat o = i * step;
            b.frame = self.horizontal ? CGRectMake(o, pad, icon, icon)
                                      : CGRectMake(pad, o, icon, icon);
        } else {
            CGFloat o = pad + scrollLength + gap;
            b.frame = self.horizontal ? CGRectMake(o, pad, icon, icon)
                                      : CGRectMake(pad, o, icon, icon);
        }
    }
    // Unclipped scroll strip (magnification pops out): hide offscreen.
    for (NSUInteger i = 0; i < appCount; i++) {
        CGFloat o = i * step;
        CGFloat vis = self.horizontal ? offset.x : offset.y;
        self.buttons[i].hidden = (o + icon < vis - 2 || o > vis + scrollLength + 2);
    }
    NSUInteger dotIndex = 0;
    for (UIView *sub in self.scrollView.subviews) {
        if (sub.tag != 9000) continue;
        CGFloat o = dotIndex * step + icon / 2 - 2.5;
        sub.frame = self.horizontal
            ? CGRectMake(o, thickness - 6, 5, 5)
            : CGRectMake(self.onRight ? thickness - 6 : 1, o, 5, 5);
        CGFloat vis = self.horizontal ? offset.x : offset.y;
        CGFloat bo = dotIndex * step;
        sub.hidden = (bo + icon < vis - 2 || bo > vis + scrollLength + 2);
        dotIndex++;
    }
    for (UIView *sub in self.scrollView.subviews) {
        if (sub.tag < 9200) continue;
        NSUInteger i = (NSUInteger)(sub.tag - 9200);
        if (i >= appCount) { sub.hidden = YES; continue; }
        CGFloat o = i * step;
        // x badge centred exactly on the icon's outer top corner
        // (owner: align with the icon), half outside the icon:
        // top-right corner for the bottom and left-edge docks,
        // top-left corner for a right-edge dock so it stays on
        // screen. Icon frame is (pad, o) vertical / (o, pad)
        // horizontal, so the corner is (pad, o) / (pad + icon, o)
        // / (o + icon, pad); badge origin = corner - 10.
        sub.frame = self.horizontal
            ? CGRectMake(o + icon - 10, pad - 10, 20, 20)
            : CGRectMake(self.onRight ? pad - 10 : pad + icon - 10,
                         o - 10, 20, 20);
        CGFloat vis = self.horizontal ? offset.x : offset.y;
        [self refreshRunningSet];
        sub.hidden = YES ||
            (o + icon < vis - 2 || o > vis + scrollLength + 2);
        if (!sub.hidden) [self.scrollView bringSubviewToFront:sub];
    }
    // Collapsed: star bead flush against its edge. Its Y comes straight
    // from the saved fraction, never from the (much taller) dock frame:
    // deriving it from the dock center made the bead jump toward the
    // middle whenever the dock was clamped to fit the screen.
    CGFloat bead = 34;
    // Never rest in a corner / under the status bar, whatever an
    // older build saved: bead centre stays 88pt from top and bottom.
    CGFloat beadY = MIN(MAX(88, self.centerYFrac > 0
        ? bounds.size.height * self.centerYFrac : bounds.size.height / 2),
        MAX(88, bounds.size.height - 88));
    // Horizontal bead rests at its saved height (free to move up from
    // the bottom), only kept clear of the status bar.
    CGFloat horizY = (self.draggingDock && self.collapsed)
        ? MIN(MAX(88, self.centerYFrac > 0
                  ? bounds.size.height * self.centerYFrac
                  : LCDockBottomCenterY(bounds.size.height)),
              MAX(88, bounds.size.height - 28))
        : LCDockBottomCenterY(bounds.size.height);
    CGFloat hx, hy;
    if (self.draggingDock && self.collapsed) {
        hx = MIN(MAX(0, bounds.size.width * self.centerXFrac - bead / 2),
                 bounds.size.width - bead);
        CGFloat dragY = self.horizontal ? horizY : beadY;
        hy = MIN(MAX(0, dragY - bead / 2), bounds.size.height - bead);
    } else if (self.horizontal) {
        CGFloat anchorX = bounds.size.width / 2;
        hx = MIN(MAX(0, anchorX - bead / 2), bounds.size.width - bead);
        hy = MIN(MAX(0, horizY - bead / 2), bounds.size.height - bead);
    } else {
        hx = self.onRight ? bounds.size.width - bead : 0;
        hy = MIN(MAX(0, beadY - bead / 2), bounds.size.height - bead);
    }
    self.handle.frame = CGRectMake(hx, hy, bead, bead);
    self.handle.layer.cornerRadius = 10; // rounded-square star bead, as video
    self.handle.hidden = NO;
    self.handle.alpha = self.collapsed ? 1 : 0;
    UILabel *grip = [self.handle viewWithTag:9100];
    grip.frame = self.handle.bounds;
    grip.text = @"✦";
}

// Adopt the shared position + collapsed state. The hidden process
// keeps syncing so that when ownership flips it appears in the same
// place and form, instead of its own stale bead on the other side.
- (void)syncFromSharedState {
    if (self.draggingDock || self.panActive) return;
    NSDictionary *st = LCDLoadState();
    if (!st) return;
    BOOL wasHorizontal = self.horizontal, wasOnRight = self.onRight;
    self.horizontal = [st[@"horizontal"] boolValue];
    self.onRight = [st[@"onRight"] boolValue];
    double cx = [st[@"centerX"] doubleValue];
    double cy = [st[@"centerY"] doubleValue];
    if (!isfinite(cx) || cx <= 0 || cx > 1)
        cx = self.onRight ? 0.96 : 0.04;
    if (!self.horizontal) self.onRight = cx > 0.5;
    if (!isfinite(cy) || cy <= 0 || cy > 1 ||
        (!self.horizontal && (cy < 0.09 || cy > 0.91)))
        cy = self.horizontal ? 0.925 : 0.5;
    cy = LCDHealedCenterY(self.horizontal, cy,
                          [st[@"version"] integerValue]);
    BOOL collapsed = st[@"collapsed"] ? [st[@"collapsed"] boolValue]
                                      : self.collapsed;
    BOOL changed = wasHorizontal != self.horizontal ||
                   wasOnRight != self.onRight ||
                   fabs(cx - self.centerXFrac) > 0.001 ||
                   fabs(cy - self.centerYFrac) > 0.001 ||
                   collapsed != self.collapsed;
    self.centerXFrac = cx; self.centerYFrac = cy;
    self.collapsed = collapsed;
    if (changed && self.window && self.buttons.count) [self layoutDock];
}

// Opened app fullscreen and on top, using LC's own machinery:
// LCLaunchMultitaskMaximized makes new windows start maximized, and
// a maximized window hides its window bar once LC's native dock is
// collapsed (DecoratedAppSceneViewController.updateVerticalConstraints).
// Our dock replaces LC's, so collapse + hide the native dock, maximize
// any visible window that is not, and raise the last opened app's
// window (and its hosting view) above everything else in the host.
- (void)ensureFullscreenFront {
    // Single-task: a classic guest is already fullscreen on top;
    // do not maximize/raise leftover multitask windows over it.
    return;
    if (![self isHostProcess]) return;
    @try {
        for (NSString *name in @[@"lcUserDefaults", @"lcSharedDefaults"]) {
            SEL sel = NSSelectorFromString(name);
            if ([NSUserDefaults respondsToSelector:sel]) {
                id d = ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, sel);
                if ([d isKindOfClass:NSUserDefaults.class])
                    [d setBool:YES forKey:@"LCLaunchMultitaskMaximized"];
            }
        }
        [NSUserDefaults.standardUserDefaults setBool:YES
            forKey:@"LCLaunchMultitaskMaximized"];
        NSArray *windows = [self decoratedWindows];
        NSMutableArray *visible = [NSMutableArray array];
        for (UIViewController *vc in windows) {
            if (!(vc.isViewLoaded && !vc.view.hidden && vc.view.alpha > 0.05 &&
                  vc.view.superview))
                continue;
            NSString *wuuid = [self decoratedUUID:vc];
            if (wuuid.length && self.closedUUIDs[wuuid]) {
                // x-closed: never raise/maximize it again.
                continue;
            }
            BOOL minimized = NO;
            for (NSString *msel in @[@"isMinimized", @"minimized"]) {
                SEL sel = NSSelectorFromString(msel);
                if ([vc respondsToSelector:sel]) {
                    minimized = ((BOOL (*)(id, SEL))objc_msgSend)(vc, sel);
                    break;
                }
            }
            if (minimized) continue;
            [visible addObject:vc];
        }
        if (!visible.count) return;
        Class mgrCls = [self hostClass:@"MultitaskDockManager"];
        SEL sharedSel = NSSelectorFromString(@"shared");
        id mgr = (mgrCls && [mgrCls respondsToSelector:sharedSel])
            ? ((id (*)(id, SEL))objc_msgSend)(mgrCls, sharedSel) : nil;
        if (mgr) {
            SEL collapsedSel = NSSelectorFromString(@"isCollapsed");
            BOOL collapsed = [mgr respondsToSelector:collapsedSel] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(mgr, collapsedSel);
            if (!collapsed) {
                SEL setSel = NSSelectorFromString(@"setIsCollapsed:");
                if ([mgr respondsToSelector:setSel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, setSel, YES);
                    SEL notifySel = NSSelectorFromString(@"notifyDockCollapseChanged");
                    if ([mgr respondsToSelector:notifySel])
                        ((void (*)(id, SEL))objc_msgSend)(mgr, notifySel);
                    LCDLog(@"fullscreen native dock collapsed");
                } else {
                    SEL toggleSel = NSSelectorFromString(@"toggleDockCollapse");
                    if ([mgr respondsToSelector:toggleSel])
                        ((void (*)(id, SEL))objc_msgSend)(mgr, toggleSel);
                }
            }
            SEL hideSel = NSSelectorFromString(@"hideDock");
            if ([mgr respondsToSelector:hideSel])
                ((void (*)(id, SEL))objc_msgSend)(mgr, hideSel);
        }
        // Raise in order, last opened last so it ends up on top.
        [visible sortUsingComparator:^NSComparisonResult(UIViewController *a,
                                                          UIViewController *b) {
            BOOL aLast = self.lastOpenedUUID.length &&
                [[self decoratedUUID:a] isEqualToString:self.lastOpenedUUID];
            BOOL bLast = self.lastOpenedUUID.length &&
                [[self decoratedUUID:b] isEqualToString:self.lastOpenedUUID];
            return aLast == bLast ? NSOrderedSame
                                  : (aLast ? NSOrderedDescending : NSOrderedAscending);
        }];
        for (UIViewController *vc in visible) {
            UIView *hosting = vc.view.superview;
            if (hosting.superview)
                [hosting.superview bringSubviewToFront:hosting];
            [hosting bringSubviewToFront:vc.view];
            SEL maxSel = NSSelectorFromString(@"isMaximized");
            SEL doMaxSel = NSSelectorFromString(@"maximizeWindow");
            BOOL maximized = [vc respondsToSelector:maxSel] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(vc, maxSel);
            CGRect hostBounds = hosting.bounds;
            BOOL undersized = hostBounds.size.width > 50 &&
                (vc.view.frame.size.width < hostBounds.size.width - 2 ||
                 vc.view.frame.size.height < hostBounds.size.height - 2);
            if ((!maximized || undersized) &&
                [vc respondsToSelector:doMaxSel]) {
                LCDLog(@"fullscreen maximize %@ frame=%@ host=%@ max=%d",
                       [self decoratedUUID:vc] ?: @"",
                       NSStringFromCGRect(vc.view.frame),
                       NSStringFromCGRect(hostBounds), maximized);
                ((void (*)(id, SEL))objc_msgSend)(vc, doMaxSel);
            }
            // Still windowed after LC's own maximize (first app on
            // device stayed windowed with its title bar): pin the
            // decorated view to the full hosting bounds ourselves.
            if (undersized && hostBounds.size.width > 50 &&
                (vc.view.frame.size.width < hostBounds.size.width - 2 ||
                 vc.view.frame.size.height < hostBounds.size.height - 2)) {
                vc.view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                    UIViewAutoresizingFlexibleHeight;
                vc.view.frame = hostBounds;
                [vc.view setNeedsLayout];
                [vc.view layoutIfNeeded];
                LCDLog(@"fullscreen forced frame %@ -> %@",
                       [self decoratedUUID:vc] ?: @"",
                       NSStringFromCGRect(hostBounds));
            }
        }
    } @catch (NSException *e) {
        LCDLog(@"fullscreen exception %@", e.reason ?: e.name);
    }
}

// Only the ForegroundActive dock scene may show the dock (see
// ownership note at LCDOwnerPath). ForegroundInactive is NOT
// enough: every background multitask guest sits inactive, and
// letting inactive processes show is what stacked duplicate
// beads at each process's stale position.
- (BOOL)dockSceneActive {
    UIWindowScene *scene = self.window.windowScene;
    if (scene)
        return scene.activationState ==
            UISceneActivationStateForegroundActive;
    return UIApplication.sharedApplication.applicationState ==
        UIApplicationStateActive;
}

// Hide now + relinquish, synchronously, before this process can
// be suspended with its bead still composited over the next app.
- (void)hideDockForHandover:(NSString *)why {
    LCDRelinquishDockOwnership();
    if (self.window && !self.window.hidden) {
        self.window.hidden = YES;
        LCDLog(@"single-dock owner hidden (%@) host=%d",
               why, [self isHostProcess]);
    }
    self.guestDockHidden = YES;
}

- (void)updateOwnerVisibility {
    if (![self dockSceneActive]) {
        // Shared apps run in a virtual window whose guest scene
        // stays ForegroundInactive and never claims the dock, so
        // the host bead vanished inside them. Host fallback: after
        // 2s inactive with no fresh owner claim, host shows again.
        // A normal guest claims within that window, so no duplicate.
        if ([self isHostProcess] && self.window &&
            self.window.windowScene.activationState ==
                UISceneActivationStateForegroundInactive &&
            !LCDOtherProcessOwnsDock()) {
            double now = [NSDate timeIntervalSinceReferenceDate];
            if (!self.hostInactiveSince) self.hostInactiveSince = now;
            if (now - self.hostInactiveSince >= 2.0) {
                LCDClaimDockOwnership();
                if (self.window.hidden) {
                    [self syncFromSharedState];
                    if (self.buttons.count) [self layoutDock];
                    self.window.hidden = NO;
                    LCDLog(@"shared-app host fallback shown");
                }
                self.guestDockHidden = NO;
                return;
            }
        } else {
            self.hostInactiveSince = 0;
        }
        [self hideDockForHandover:@"scene not active"];
        return;
    }
    self.hostInactiveSince = 0;
    // Active, but another live process claimed first during a
    // transition where both report active: stay hidden until it
    // relinquishes (deactivation) or its claim stales.
    if (LCDOtherProcessOwnsDock()) {
        if (self.window && !self.window.hidden) {
            self.window.hidden = YES;
            LCDLog(@"single-dock owner hidden (other owner) host=%d",
                   [self isHostProcess]);
        }
        self.guestDockHidden = YES;
        return;
    }
    LCDClaimDockOwnership();
    if (self.window && self.window.hidden) {
        // Appear exactly as the previous owner left it (shared
        // position + collapsed state), never as this process's
        // stale bead on the other side.
        [self syncFromSharedState];
        if (self.buttons.count) [self layoutDock];
        self.window.hidden = NO;
        LCDLog(@"bead-fast owner shown host=%d", [self isHostProcess]);
    }
    self.guestDockHidden = NO;
}

- (void)install {
    // Scene-activation notifications fire for every switch; coalesce
    // them instead of rebuilding the dock mid-transition.
    if (!self.window) { [self installNow]; return; }
    if (self.installScheduled) return;
    self.installScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.installScheduled = NO;
        [self installNow];
    });
}

- (void)installNow {
  @try {
    // Never move an existing dock window between scenes: reassigning
    // windowScene during a switch transition is a crash suspect and
    // put the host dock inside guest task scenes. Recreate only if
    // its scene disconnected.
    if (self.window && self.window.windowScene &&
        ![UIApplication.sharedApplication.connectedScenes
            containsObject:self.window.windowScene]) {
        LCDLog(@"dock window scene disconnected, recreating");
        self.window.hidden = YES;
        self.window = nil; self.dock = nil; self.dockBG = nil;
        self.scrollView = nil; self.handle = nil; self.nameLabel = nil;
        [self.buttons removeAllObjects];
    }
    UIWindowScene *scene = self.window.windowScene ?: self.foregroundScene;
    if (!scene) return;
    if (!self.window) {
        self.window = [[LCDockWindow alloc] initWithWindowScene:scene];
        self.window.hidden = YES; // shown only by updateOwnerVisibility
        self.window.windowLevel = UIWindowLevelAlert - 1;
        self.window.backgroundColor = UIColor.clearColor;
        self.window.opaque = NO;
        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = UIColor.clearColor;
        vc.view.opaque = NO;
        vc.view.clipsToBounds = NO;
        self.window.rootViewController = vc;

        self.dock = [[UIView alloc] init];
        self.dock.backgroundColor = UIColor.clearColor;
        self.dock.clipsToBounds = NO;
        UIBlurEffect *blur = [UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];
        self.dockBG = [[UIVisualEffectView alloc] initWithEffect:blur];
        self.dockBG.layer.borderWidth = 0.5;
        self.dockBG.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.55].CGColor;
        self.dockBG.userInteractionEnabled = NO;
        [self.dock addSubview:self.dockBG];
        [vc.view addSubview:self.dock];
        self.window.dockView = self.dock;

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(dockPanned:)];
        pan.cancelsTouchesInView = NO;
        [self.dock addGestureRecognizer:pan];
        UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(dockDragged:)];
        drag.minimumPressDuration = 0.45;
        drag.allowableMovement = 12; // sliding = magnification, not dock drag
        [self.dock addGestureRecognizer:drag];
        // Long-press either end of the dock: hold to auto-scroll
        // through all apps, release stops (owner 2026-12-24).
        // Fires before icon close-mode (0.5s) and dock drag (0.45s);
        // a middle press does nothing here, so those still work.
        UILongPressGestureRecognizer *hold =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(dockHoldScrolled:)];
        hold.minimumPressDuration = 0.32;
        hold.allowableMovement = 28;
        [self.dock addGestureRecognizer:hold];

        self.handle = [[UIView alloc] init];
        self.handle.backgroundColor = [UIColor colorWithWhite:1 alpha:0.88];
        self.handle.layer.cornerRadius = 10;
        self.handle.layer.borderWidth = 0.5;
        self.handle.layer.borderColor = [UIColor colorWithWhite:0.6 alpha:0.4].CGColor;
        self.handle.layer.shadowColor = UIColor.blackColor.CGColor;
        self.handle.layer.shadowOpacity = 0.22;
        self.handle.layer.shadowRadius = 8;
        self.handle.layer.shadowOffset = CGSizeMake(0, 3);
        UILabel *grip = [[UILabel alloc] init];
        grip.tag = 9100;
        grip.text = @"✦";
        grip.font = [UIFont systemFontOfSize:17];
        grip.textColor = UIColor.blackColor;
        grip.textAlignment = NSTextAlignmentCenter;
        grip.userInteractionEnabled = NO;
        [self.handle addSubview:grip];
        [vc.view addSubview:self.handle];
        self.window.handleView = self.handle;
        [self.handle addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTapped)]];
        UIPanGestureRecognizer *handlePan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(beadPanned:)];
        [self.handle addGestureRecognizer:handlePan];

        self.nameLabel = [[UILabel alloc] init];
        self.nameLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.nameLabel.textColor = UIColor.blackColor;
        self.nameLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
        self.nameLabel.layer.cornerRadius = 9;
        self.nameLabel.layer.masksToBounds = YES;
        self.nameLabel.textAlignment = NSTextAlignmentCenter;
        self.nameLabel.alpha = 0;
        self.nameLabel.userInteractionEnabled = NO;
        [vc.view addSubview:self.nameLabel];

        // Tap blank area (outside dock/bead) collapses back to the bead.
        UITapGestureRecognizer *blankTap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(blankTapped:)];
        blankTap.cancelsTouchesInView = NO;
        blankTap.delaysTouchesBegan = NO;
        blankTap.delaysTouchesEnded = NO;
        [vc.view addGestureRecognizer:blankTap];
    } // existing window stays pinned to its scene (see above)
    [self syncFromSharedState];
    BOOL first = !self.didFirstInstall;
    self.didFirstInstall = YES;
    if ([self isHostProcess]) {
        LCDSyncSharedTweaks();
        [NSUserDefaults.standardUserDefaults setBool:NO
                                              forKey:@"LCLaunchInMultitaskMode"];
        // Pending guest request must be honoured whenever the host
        // UI comes back, not only on first install: a suspended host
        // misses the Darwin post, the guest falls back home, and the
        // request then sat unclaimed (tap opened nothing) until the
        // 60s timer. Claim is atomic + delayed/coalesced, so this
        // cannot double-launch or re-enter mid-transition.
        if (!self.requestProcessScheduled) {
            self.requestProcessScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                self.requestProcessScheduled = NO;
                [self processLaunchRequest];
            });
        }
    }
    if (first)
        LCDLog(@"install host=%d sceneActive=%ld buttons=%lu",
               [self isHostProcess], (long)scene.activationState,
               (unsigned long)self.buttons.count);
    self.window.frame = scene.coordinateSpace.bounds;
    // Every process's dock starts hidden; only the ForegroundActive
    // owner is shown by the ownership check. Never host dock +
    // guest bead, never two guest beads.
    [self updateOwnerVisibility];
    if (self.buttons.count) [self layoutDock];
    // Full app scan + rebuild on every activation froze/jetsammed
    // during switches (every guest process did it). Scan on first
    // install / empty dock; the 60s timer keeps the list fresh.
    if (first || !self.buttons.count) {
        [self scanAppsAsync:^(BOOL changed) {
            if (!self.buttons.count || changed) [self rebuild];
            else { [self layoutDock]; [self updateRunningIndicators]; }
        }];
    } else {
        [self updateRunningIndicators];
    }
  } @catch (NSException *e) { LCDLog(@"install exception %@", e.reason ?: e.name); }
}

#pragma mark - Actions

// After close an app: if nothing else is running, go home.
// LC closing the last window does not reliably foreground the
// home scene itself, so the dead app stayed on screen.
- (void)returnHomeIfLastClosed:(LCDockApp *)app {
    if (![self isHostProcess] || !app) return;
    if (app.uuid.length) {
        self.closedUUIDs[app.uuid] =
            @([NSDate timeIntervalSinceReferenceDate]);
        if ([self.homeAfterCloseUUID isEqualToString:app.uuid])
            self.homeAfterCloseUUID = nil; // fresh close, may home again
    }
    for (NSNumber *delay in @[@0.4, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (app.uuid.length &&
                [self.homeAfterCloseUUID isEqualToString:app.uuid])
                return; // already homed for this close
            [self refreshRunningSetForced:YES];
            NSMutableSet<NSString *> *remaining =
                [NSMutableSet setWithSet:self.runningUUIDs ?: [NSSet set]];
            if (app.uuid.length) [remaining removeObject:app.uuid];
            [remaining minusSet:[NSSet setWithArray:self.closedUUIDs.allKeys]];
            // A window LC has not registered yet still counts.
            for (UIViewController *vc in [self decoratedWindows]) {
                NSString *uuid = [self decoratedUUID:vc];
                if (uuid.length && ![uuid isEqualToString:app.uuid] &&
                    !self.closedUUIDs[uuid])
                    [remaining addObject:uuid];
            }
            for (NSString *uuid in self.launchingUUIDs.allKeys)
                if (![uuid isEqualToString:app.uuid] &&
                    !self.closedUUIDs[uuid])
                    [remaining addObject:uuid];
            if (remaining.count) {
                LCDLog(@"close %@ not last, %lu still running",
                       app.folderName, (unsigned long)remaining.count);
                return;
            }
            self.homeAfterCloseUUID = app.uuid ?: @"";
            LCDLog(@"close last app %@, return home", app.folderName);
            [self collapseDock];
            [self goHomeClassic];
            [self scheduleRunningRefresh];
        });
    }
}

// If LC's close only minimized / teardown lagged and the window or
// native task is still alive shortly after x, close it again. The
// tombstone timestamp must be unchanged: an explicit relaunch clears
// it, and then this must not kill the fresh instance.
- (void)scheduleRecloseEnforcement:(LCDockApp *)app
                         closedAt:(NSTimeInterval)closedAt {
    if (![self isHostProcess] || !app.uuid.length) return;
    for (NSNumber *delay in @[@0.8, @2.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSNumber *cur = self.closedUUIDs[app.uuid];
            if (!cur || fabs(cur.doubleValue - closedAt) > 0.001) return;
            BOOL alive = NO;
            for (UIViewController *vc in [self decoratedWindows]) {
                if (![app.uuid isEqualToString:[self decoratedUUID:vc]])
                    continue;
                if (vc.isViewLoaded && !vc.view.hidden &&
                    vc.view.alpha > 0.05 && vc.view.superview) {
                    alive = YES;
                    vc.view.hidden = YES;
                    SEL cw = NSSelectorFromString(@"closeWindow");
                    if ([vc respondsToSelector:cw])
                        ((void (*)(id, SEL))objc_msgSend)(vc, cw);
                }
            }
            NSDictionary *task = [self nativeTaskForApp:app];
            if ([task[@"running"] boolValue]) {
                alive = YES;
                Class winMgr = [self hostClass:@"MultitaskWindowManager"];
                SEL close = NSSelectorFromString(
                    @"orbitCloseTaskWithBundleId:dataUUID:");
                if (winMgr && [winMgr respondsToSelector:close])
                    for (NSString *bid in @[app.folderName ?: @"",
                                            app.bundleId ?: @""])
                        if (bid.length &&
                            ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
                                winMgr, close, bid, app.uuid))
                            break;
            }
            if (alive) {
                LCDLog(@"reclose enforcement %@ still alive, closed again",
                       app.folderName);
                [self refreshRunningSetForced:YES];
                [self updateRunningIndicators];
                [self layoutDock];
            }
        });
    }
}

- (BOOL)closeApp:(LCDockApp *)app {
  @try {
    // Tombstone first, before LC teardown: every timer/retry/request
    // path checks it, so nothing can raise or relaunch this app
    // while it is closing (owner 2026-12-24: x-closed app returned).
    NSTimeInterval closedAt = [NSDate timeIntervalSinceReferenceDate];
    if (app.uuid.length) {
        self.closedUUIDs[app.uuid] = @(closedAt);
        [self.launchingUUIDs removeObjectForKey:app.uuid];
        [self.signingUUIDs removeObjectForKey:app.uuid];
        if ([self.lastOpenedUUID isEqualToString:app.uuid])
            self.lastOpenedUUID = nil;
    }
    LCDLog(@"close tombstone %@ uuid=%@", app.folderName, app.uuid ?: @"");
    if ([self isHostProcess]) {
        [self scheduleRecloseEnforcement:app closedAt:closedAt];
        // Native window task (if this LC has the orbit close API).
        Class winMgr = [self hostClass:@"MultitaskWindowManager"];
        SEL close = NSSelectorFromString(@"orbitCloseTaskWithBundleId:dataUUID:");
        if (winMgr && [winMgr respondsToSelector:close] && app.uuid.length) {
            for (NSString *bid in @[app.folderName ?: @"", app.bundleId ?: @""]) {
                if (!bid.length) continue;
                if (((BOOL (*)(id, SEL, id, id))objc_msgSend)(winMgr, close, bid, app.uuid))
                    return YES;
            }
        }
        // Virtual window: LC's own closeWindow terminates the guest.
        for (UIViewController *vc in [self decoratedWindows]) {
            if (![app.uuid isEqualToString:[self decoratedUUID:vc]]) continue;
            SEL cw = NSSelectorFromString(@"closeWindow");
            if ([vc respondsToSelector:cw]) {
                ((void (*)(id, SEL))objc_msgSend)(vc, cw);
                if (vc.isViewLoaded) vc.view.hidden = YES;
                return YES;
            }
        }
        return NO;
    }
    // Guest: host closes that multitask window; never classic.
    [self ensureContainer:app];
    NSString *nonce = [self sendRequestForApp:app action:@"close"];
    BOOL isCurrent = [app.bundleId isEqualToString:
                      NSBundle.mainBundle.bundleIdentifier];
    BOOL inAppex = [(NSBundle.mainBundle.executablePath ?: @"")
                    containsString:@".appex/"];
    if (nonce && !inAppex) {
        // Classic guest: no host claims this. Clear the request so
        // it cannot act later when the host returns; closing the
        // current app lands on LC home.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if ([self requestStillPending:nonce]) {
                [NSFileManager.defaultManager
                    removeItemAtPath:LCDRequestPath() error:nil];
                if (isCurrent) {
                    LCDLog(@"single-task guest close current, home");
                    [self goHomeClassic];
                }
            }
        });
    }
    return nonce != nil;
  } @catch (__unused NSException *e) {}
    return NO;
}

- (void)buttonTapped:(UIButton *)sender {
    self.suppressNextTap = NO; // rewrite: never swallow an icon tap
    // Icon bounce, in parallel with the switch.
    [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{ sender.transform = CGAffineTransformMakeScale(1.18, 1.18); }
                     completion:^(BOOL finished) {
        [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.55
              initialSpringVelocity:0.8 options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ sender.transform = CGAffineTransformIdentity; }
                         completion:nil];
    }];
    if (self.closeMode) { self.closeMode = NO; [self layoutDock]; return; }
    if (sender.tag == -1) { [self goHome]; return; }
    if (sender.tag >= 0 && sender.tag < (NSInteger)self.apps.count) {
        [self launchApp:self.apps[sender.tag]];
        [self collapseDock]; // opened app fullscreen; bead only
        for (NSNumber *delay in @[@0.1, @0.4, @1.2, @2.5])
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self ensureFullscreenFront];
            });
    }
}

- (void)animateLayoutSpring {
    [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.5
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{ [self layoutDock]; } completion:nil];
}

- (void)trackDragVelocity:(CGPoint)p began:(BOOL)began {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (began) {
        self.dragVelocityX = 0;
    } else {
        NSTimeInterval dt = now - self.lastDragTime;
        if (dt > 0.008) {
            CGFloat vx = (p.x - self.lastDragPoint.x) / dt;
            self.dragVelocityX = self.dragVelocityX * 0.4 + vx * 0.6;
        }
    }
    self.lastDragPoint = p;
    self.lastDragTime = now;
}

// Release: a horizontal dock stays horizontal at whatever height it
// was dropped (drag it up from the bottom and it rests there), unless
// the bead is dropped against a side edge. From vertical, dropping
// near the bottom makes a horizontal dock raised above the home
// indicator; otherwise snap to the nearest left/right edge. Saved.
- (void)snapToEdgeWithVelocityX:(CGFloat)vx {
    CGRect bounds = self.window.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return;
    BOOL wasHorizontal = self.horizontal;
    self.draggingDock = NO;
    CGFloat dropX = bounds.size.width * self.centerXFrac;
    CGFloat dropY = bounds.size.height * self.centerYFrac;
    CGSize size = self.dock.bounds.size; // frame is scaled when collapsed
    CGFloat centerX, centerY;
    BOOL nearSide = dropX < 36 || dropX > bounds.size.width - 36;
    if (wasHorizontal && !(nearSide && dropY < bounds.size.height - 160)) {
        // Bottom dock snaps back centred at the screenshot anchor
        // (above the tab bar), like the sides snap flush.
        self.horizontal = YES;
        self.onRight = dropX > bounds.size.width / 2;
        centerX = bounds.size.width / 2;
        centerY = LCDockBottomCenterY(bounds.size.height);
    } else if (!wasHorizontal && dropY > bounds.size.height - 160) {
        // Bottom drop: horizontal dock snapped to the same anchor.
        self.horizontal = YES;
        self.collapsed = NO;
        self.onRight = dropX > bounds.size.width / 2;
        centerX = bounds.size.width / 2;
        centerY = LCDockBottomCenterY(bounds.size.height);
    } else {
        // Side drop: vertical dock flush to the nearest edge.
        self.horizontal = NO;
        (void)vx; // snap to the side it was dropped on, never fling across
        self.onRight = dropX > bounds.size.width / 2;
        centerY = dropY;
        if (self.collapsed) {
            centerX = self.onRight ? bounds.size.width - 17 : 17;
            centerY = MIN(MAX(88, centerY),
                          MAX(88, bounds.size.height - 88));
        } else {
            centerX = self.onRight ? bounds.size.width - 28 : 28;
            CGFloat half = MAX(size.width, size.height) / 2;
            // Vertical dock height after the mode switch is the long side.
            centerY = MIN(MAX(half, centerY),
                          MAX(half, bounds.size.height - half));
        }
    }
    self.centerXFrac = centerX / bounds.size.width;
    self.centerYFrac = centerY / bounds.size.height;
    LCDSaveState(self.horizontal, self.onRight,
                 self.centerXFrac, self.centerYFrac, self.collapsed);
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self animateLayoutSpring];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ self.suppressNextTap = NO; });
}

// Long-press and drag: move the dock freely, snaps to an edge on release.
- (void)dockDragged:(UILongPressGestureRecognizer *)g {
    UIView *root = self.window.rootViewController.view;
    CGPoint p = [g locationInView:root];
    CGRect bounds = self.window.bounds;
    if (g.state == UIGestureRecognizerStateBegan) {
        if (self.panActive || self.closeMode || self.holdScrolling) return;
        if (!self.collapsed && self.buttons.count) {
            UIButton *home = self.buttons.lastObject;
            CGPoint inDock = [g locationInView:self.dock];
            if (CGRectContainsPoint(home.frame, inDock)) return;
        }
        self.draggingDock = YES;
        self.suppressNextTap = YES;
        [self resetMagnification];
        CGPoint c = self.collapsed
            ? CGPointMake(CGRectGetMidX(self.handle.frame),
                          CGRectGetMidY(self.handle.frame))
            : CGPointMake(CGRectGetMidX(self.dock.frame),
                          CGRectGetMidY(self.dock.frame));
        self.dragGrabOffset = CGPointMake(p.x - c.x, p.y - c.y);
        [self trackDragVelocity:p began:YES];
        [[[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    } else if (g.state == UIGestureRecognizerStateChanged && self.draggingDock) {
        [self trackDragVelocity:p began:NO];
        CGPoint c = CGPointMake(p.x - self.dragGrabOffset.x,
                                p.y - self.dragGrabOffset.y);
        c.x = MIN(MAX(20, c.x), bounds.size.width - 20);
        c.y = MIN(MAX(20, c.y), bounds.size.height - 20);
        self.centerXFrac = c.x / bounds.size.width;
        self.centerYFrac = c.y / bounds.size.height;
        [self layoutDock];
    } else if ((g.state == UIGestureRecognizerStateEnded ||
                g.state == UIGestureRecognizerStateCancelled) && self.draggingDock) {
        [self snapToEdgeWithVelocityX:
            g.state == UIGestureRecognizerStateEnded ? self.dragVelocityX : 0];
    }
}

- (void)homeLongPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    self.horizontal = !self.horizontal;
    if (self.horizontal) {
        self.centerXFrac = 0.5;
        CGFloat h = self.window.bounds.size.height;
        if (h > 0) self.centerYFrac = LCDockBottomCenterY(h) / h;
    }
    // A horizontal dock may rest near the bottom; a vertical one may
    // not, or the next restore would reset it to mid-edge.
    if (!self.horizontal)
        self.centerYFrac = MIN(MAX(0.10, self.centerYFrac), 0.90);
    LCDSaveState(self.horizontal, self.onRight,
                 self.centerXFrac, self.centerYFrac, self.collapsed);
    [self animateLayoutSpring];
}

// Star bead: drag freely, snaps to left/right edge on release,
// tap expands the Dock there.
- (void)beadPanned:(UIPanGestureRecognizer *)g {
    UIView *root = self.window.rootViewController.view;
    CGPoint p = [g locationInView:root];
    CGRect bounds = self.window.bounds;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.draggingDock = YES;
        self.suppressNextTap = YES;
        self.dragGrabOffset = CGPointMake(
            p.x - CGRectGetMidX(self.handle.frame),
            p.y - CGRectGetMidY(self.handle.frame));
        [self trackDragVelocity:p began:YES];
    } else if (g.state == UIGestureRecognizerStateChanged && self.draggingDock) {
        [self trackDragVelocity:p began:NO];
        CGPoint c = CGPointMake(p.x - self.dragGrabOffset.x,
                                p.y - self.dragGrabOffset.y);
        c.x = MIN(MAX(18, c.x), bounds.size.width - 18);
        // Horizontal bead may travel the full height; vertical bead
        // stays clear of the corners (bottom drop converts instead).
        CGFloat maxY = self.horizontal ? bounds.size.height - 28
                                       : bounds.size.height - 88;
        c.y = MIN(MAX(88, c.y), MAX(88, maxY));
        self.centerXFrac = c.x / bounds.size.width;
        self.centerYFrac = c.y / bounds.size.height;
        [self layoutDock];
    } else if ((g.state == UIGestureRecognizerStateEnded ||
                g.state == UIGestureRecognizerStateCancelled) && self.draggingDock) {
        [self snapToEdgeWithVelocityX:
            g.state == UIGestureRecognizerStateEnded ? self.dragVelocityX : 0];
    }
}

- (void)collapseDock {
    self.closeMode = NO;
    if (self.collapsed) return;
    self.collapsed = YES;
    LCDSaveCollapsed(YES);
    [self stopAutoScroll];
    [self stopHoldScroll];
    self.holdScrolling = NO;
    [self resetMagnification];
    [self animateLayoutSpring];
}

- (void)blankTapped:(UITapGestureRecognizer *)g {
    if (self.collapsed || self.draggingDock || self.panActive) return;
    CGPoint p = [g locationInView:self.window.rootViewController.view];
    // Dock-area taps (icons and their x badges) are never blank:
    // exiting close mode here hid the x mid-tap and ate the close.
    if (CGRectContainsPoint(CGRectInset(self.dock.frame, -26, -26), p)) return;
    if (self.closeMode) { self.closeMode = NO; [self layoutDock]; return; }
    if (CGRectContainsPoint(self.handle.frame, p)) return;
    [self collapseDock];
}

- (void)handleTapped {
    if (self.suppressNextTap) { self.suppressNextTap = NO; return; }
    [self pinRunningAppsToFront]; // running apps first on open
    self.collapsed = NO;
    LCDSaveCollapsed(NO);
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self layoutDock];
    self.dock.alpha = 0;
    CGPoint beadC = CGPointMake(CGRectGetMidX(self.handle.frame),
                                CGRectGetMidY(self.handle.frame));
    CGFloat dx = beadC.x - CGRectGetMidX(self.dock.frame);
    CGFloat dy = beadC.y - CGRectGetMidY(self.dock.frame);
    self.dock.transform = CGAffineTransformMake(0.12, 0, 0, 0.12, dx, dy);
    [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.78
          initialSpringVelocity:0.6
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.dock.alpha = 1;
        self.dock.transform = CGAffineTransformIdentity;
        self.handle.alpha = 0;
    } completion:nil];
}

- (void)resetMagnification {
    self.dragIndex = -1;
    self.liveIndex = -1;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.72
          initialSpringVelocity:0.6
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        for (UIButton *b in self.buttons) b.transform = CGAffineTransformIdentity;
        self.nameLabel.alpha = 0;
    } completion:nil];
}

// Paging entry: drop magnification instantly instead of a 0.34s
// spring fighting the paging motion.
- (void)resetMagnificationImmediate {
    self.dragIndex = -1;
    self.liveIndex = -1;
    for (UIButton *b in self.buttons) {
        [b.layer removeAllAnimations];
        b.transform = CGAffineTransformIdentity;
    }
    [self.nameLabel.layer removeAllAnimations];
    self.nameLabel.alpha = 0;
    self.lastPageText = nil;
}

- (void)showNameForIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.buttons.count) return;
    NSString *title = index < (NSInteger)self.apps.count
        ? self.apps[index].title : @"主页";
    self.nameLabel.text = title;
    [self.nameLabel sizeToFit];
    CGFloat w = self.nameLabel.bounds.size.width + 20;
    CGFloat h = 26;
    UIButton *b = self.buttons[index];
    CGPoint center = [b.superview convertPoint:b.center toView:self.window.rootViewController.view];
    CGRect dockFrame = self.dock.frame;
    CGFloat x, y;
    if (self.horizontal) {
        x = MIN(MAX(8, center.x - w / 2), self.window.bounds.size.width - w - 8);
        y = dockFrame.origin.y > h + 20 ? dockFrame.origin.y - h - 12
                                        : CGRectGetMaxY(dockFrame) + 12;
    } else if (self.onRight) {
        x = dockFrame.origin.x - w - 14;
        y = center.y - h / 2;
    } else {
        x = CGRectGetMaxX(dockFrame) + 14;
        y = center.y - h / 2;
    }
    self.nameLabel.frame = CGRectMake(x, y, w, h);
    if (self.nameLabel.alpha < 0.9)
        [UIView animateWithDuration:0.18 animations:^{ self.nameLabel.alpha = 1; }];
}

// Single-task: no mid-slide switching to running multitask
// windows. The slide still magnifies/pages, and releasing on an
// icon classic-launches it (dockPanned), replacing the current app.
- (void)liveSwitchToIndex:(NSInteger)index {
    return;
    if (index < 0 || index >= (NSInteger)self.apps.count) return;
    if (index == self.liveIndex) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastLiveSwitch < 0.6) return;
    LCDockApp *app = self.apps[index];
    if (![self isHostProcess]) {
        if (app.bundleId.length &&
            [app.bundleId isEqualToString:NSBundle.mainBundle.bundleIdentifier])
            return;
        // Only switch to apps known running; sliding over the rest
        // must not create containers or spam the host with requests.
        [self refreshRunningSet];
        if (!app.uuid.length || ![self.runningUUIDs containsObject:app.uuid])
            return;
        if ([self sendRequestForApp:app action:@"switch"]) {
            self.liveIndex = index;
            self.lastLiveSwitch = now;
            [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
        }
        return;
    }
    BOOL switched = [self openExistingWindowForApp:app];
    if (!switched) switched = [self bringVirtualWindowToFront:app];
    if (!switched) return;
    self.liveIndex = index;
    self.lastLiveSwitch = now;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
}


- (void)applyIcon:(UIImage *)img toButton:(UIButton *)b {
    [b setTitle:nil forState:UIControlStateNormal];
    [b setImage:img forState:UIControlStateNormal];
    b.imageView.contentMode = UIViewContentModeScaleAspectFill;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
    b.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
}

- (void)ensureIconForIndex:(NSUInteger)i {
    if (i >= self.apps.count || i >= self.buttons.count) return;
    UIButton *b = self.buttons[i];
    if ([b imageForState:UIControlStateNormal]) return;
    NSString *path = self.apps[i].iconPath;
    if (!path.length) return;
    UIImage *cached = self.iconCache[path];
    if (cached) { [self applyIcon:cached toButton:b]; return; }
    if ([self.iconLoading containsObject:path]) return;
    [self.iconLoading addObject:path];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [self decodeIconAtPath:path];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.iconLoading removeObject:path];
            if (!image) return;
            self.iconCache[path] = image;
            // Button may have been rebuilt for another app meanwhile.
            if (i < self.buttons.count && i < self.apps.count &&
                self.buttons[i] == b &&
                [self.apps[i].iconPath isEqualToString:path] &&
                ![b imageForState:UIControlStateNormal])
                [self applyIcon:image toButton:b];
        });
    });
}

// Called on every pan frame while paging: keep it near-free.
// Visibility only changes when the offset crosses a half-step
// bucket, so most frames return immediately; the running set is
// refreshed once, not once per x badge (that per-badge call plus
// synchronous icon decode made paging stutter).
- (void)refreshOffscreenHidden:(CGFloat)vis {
    NSInteger bucket = (NSInteger)floor(vis / 24.5);
    if (bucket == self.lastHiddenBucket) return;
    self.lastHiddenBucket = bucket;
    CGFloat icon = 42, step = 49;
    CGFloat scrollLength = self.horizontal
        ? self.scrollView.bounds.size.width : self.scrollView.bounds.size.height;
    NSUInteger appCount = self.buttons.count ? self.buttons.count - 1 : 0;
    for (NSUInteger i = 0; i < appCount; i++) {
        CGFloat o = i * step;
        BOOL hidden = (o + icon < vis - 2 || o > vis + scrollLength + 2);
        if (self.buttons[i].hidden != hidden) self.buttons[i].hidden = hidden;
        if (!hidden) [self ensureIconForIndex:i];
    }
    [self refreshRunningSet];
    for (UIView *sub in self.scrollView.subviews) {
        if (sub.tag < 9200) continue;
        NSUInteger i = (NSUInteger)(sub.tag - 9200);
        CGFloat o = i * step;
        BOOL hidden = YES ||
            (o + 42 < vis - 2 || o > vis + scrollLength + 2);
        if (sub.hidden != hidden) sub.hidden = hidden;
    }
    NSUInteger di = 0;
    for (UIView *sub in self.scrollView.subviews) {
        if (sub.tag != 9000) continue;
        CGFloat o = di * step;
        BOOL hidden = (o + icon < vis - 2 || o > vis + scrollLength + 2);
        if (sub.hidden != hidden) sub.hidden = hidden;
        di++;
    }
}

- (CGFloat)currentOffset {
    return self.horizontal ? self.scrollView.contentOffset.x
                           : self.scrollView.contentOffset.y;
}

- (void)setCurrentOffset:(CGFloat)offset {
    CGFloat contentLength = self.horizontal
        ? self.scrollView.contentSize.width : self.scrollView.contentSize.height;
    CGFloat scrollLength = self.horizontal
        ? self.scrollView.bounds.size.width : self.scrollView.bounds.size.height;
    CGFloat clamped = MIN(MAX(0, offset), MAX(0, contentLength - scrollLength));
    self.scrollView.contentOffset = self.horizontal
        ? CGPointMake(clamped, 0) : CGPointMake(0, clamped);
    [self refreshOffscreenHidden:clamped];
}

// Easy paging (owner 2026-12-24): a light flick or a long slide
// along the dock pages through every app, in multitask and in
// single-task guests alike. One page advances by all but one icon,
// so the last icon of a page is the first of the next and nothing
// is skipped. Release always snaps to a whole page and never
// launches the app under the finger.
- (CGFloat)pageLength {
    CGFloat scrollLength = self.horizontal
        ? self.scrollView.bounds.size.width
        : self.scrollView.bounds.size.height;
    return MAX(49, floor(scrollLength / 49) * 49);
}

- (CGFloat)maxPageOffset {
    CGFloat contentLength = self.horizontal
        ? self.scrollView.contentSize.width
        : self.scrollView.contentSize.height;
    CGFloat scrollLength = self.horizontal
        ? self.scrollView.bounds.size.width
        : self.scrollView.bounds.size.height;
    return MAX(0, contentLength - scrollLength);
}

- (void)showPageIndicatorForOffset:(CGFloat)offset {
    CGFloat page = [self pageLength];
    CGFloat maxOffset = [self maxPageOffset];
    NSInteger pages = maxOffset > 0
        ? (NSInteger)floor(maxOffset / page) + 1 : 1;
    NSInteger current = (NSInteger)llround(offset / page) + 1;
    current = MIN(MAX(1, current), pages);
    NSString *text = [NSString stringWithFormat:@"%ld/%ld",
                      (long)current, (long)pages];
    if ([text isEqualToString:self.lastPageText] &&
        self.nameLabel.alpha > 0.9) return;
    self.lastPageText = text;
    self.nameLabel.text = text;
    [self.nameLabel sizeToFit];
    CGFloat w = self.nameLabel.bounds.size.width + 20;
    CGFloat h = 26;
    CGRect dockFrame = self.dock.frame;
    CGFloat x, y;
    if (self.horizontal) {
        x = MIN(MAX(8, CGRectGetMidX(dockFrame) - w / 2),
                MAX(8, self.window.bounds.size.width - w - 8));
        y = dockFrame.origin.y > h + 20 ? dockFrame.origin.y - h - 12
                                        : CGRectGetMaxY(dockFrame) + 12;
    } else if (self.onRight) {
        x = dockFrame.origin.x - w - 14;
        y = CGRectGetMidY(dockFrame) - h / 2;
    } else {
        x = CGRectGetMaxX(dockFrame) + 14;
        y = CGRectGetMidY(dockFrame) - h / 2;
    }
    self.nameLabel.frame = CGRectMake(x, y, w, h);
    [self.nameLabel.layer removeAllAnimations];
    self.nameLabel.alpha = 1;
}

// Finger-following magnification; returns nearest index.
- (NSInteger)updateMagnificationAtPoint:(CGPoint)p {
    CGFloat icon = 42, gap = 7, pad = 7, step = icon + gap;
    CGFloat axis = (self.horizontal ? p.x : p.y) - pad + [self currentOffset];
    NSInteger nearest = -1; CGFloat nearestDist = 1e9;
    NSUInteger appCount = self.buttons.count ? self.buttons.count - 1 : 0;
    for (NSUInteger i = 0; i < self.buttons.count; i++) {
        UIButton *b = self.buttons[i];
        if (b.hidden) continue;
        CGFloat dist = (i < appCount)
            ? fabs(axis - (i * step + icon / 2))
            : (CGRectContainsPoint(b.frame, p) ? 0 : 1e9);
        CGFloat falloff = exp(-pow(dist / 54.0, 2));
        CGFloat scale = 1.0 + 0.78 * falloff;
        CGFloat pop = (scale - 1.0) * 38.0;
        CGAffineTransform tr = CGAffineTransformMakeScale(scale, scale);
        if (self.horizontal) tr = CGAffineTransformTranslate(tr, 0, -pop / scale);
        else tr = CGAffineTransformTranslate(tr, (self.onRight ? -pop : pop) / scale, 0);
        b.transform = tr;
        b.layer.zPosition = scale * 10;
        if (dist < nearestDist) { nearestDist = dist; nearest = (NSInteger)i; }
    }
    if (nearest != self.dragIndex && nearest >= 0) {
        [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
        [self showNameForIndex:nearest];
    }
    self.dragIndex = nearest;
    return nearest;
}

// Hold-to-scroll (owner 2026-12-24): long-press either end of the
// expanded dock and the list auto-scrolls that way, speeding up
// the longer it is held; release stops and snaps to a whole page.
// Also engages while paging if the finger is held at an end.
- (CGFloat)holdDirectionAtPoint:(CGPoint)p {
    if (self.collapsed || [self maxPageOffset] <= 0) return 0;
    CGFloat pad = 7, icon = 42, gap = 7;
    CGFloat dockLength = self.horizontal
        ? self.dock.bounds.size.width : self.dock.bounds.size.height;
    CGFloat scrollEnd = dockLength - pad - gap - icon; // home sits past this
    CGFloat axisPos = self.horizontal ? p.x : p.y;
    if (axisPos < pad + 64) return -1;
    if (axisPos > scrollEnd - 64 && axisPos < scrollEnd + gap) return 1;
    return 0;
}

- (void)startHoldScroll:(CGFloat)direction {
    if (direction == 0) return;
    if (self.holdLink && self.holdDirection == direction) return;
    self.holdDirection = direction;
    self.holdStart = CACurrentMediaTime();
    [self stopSnap];
    [self prefetchIconsAroundOffset:[self currentOffset]];
    if (!self.holdLink) {
        self.holdLink = [CADisplayLink displayLinkWithTarget:self
                                                    selector:@selector(holdTick:)];
        [self.holdLink addToRunLoop:NSRunLoop.mainRunLoop
                            forMode:NSRunLoopCommonModes];
        LCDLog(@"hold auto-scroll start dir=%.0f", direction);
    }
}

- (void)stopHoldScroll {
    [self.holdLink invalidate];
    self.holdLink = nil;
    self.holdDirection = 0;
}

- (void)holdTick:(CADisplayLink *)link {
    NSTimeInterval elapsed = CACurrentMediaTime() - self.holdStart;
    CGFloat speed = MIN(620, 260 + elapsed * 260); // pt/s, ramps up
    CGFloat before = [self currentOffset];
    [self setCurrentOffset:before +
        self.holdDirection * speed * link.duration];
    CGFloat moved = [self currentOffset] - before;
    // While paging, shift the finger-tracking origin by the same
    // amount so the list does not fight the finger on release.
    if (self.panPaging) self.panPageStartOffset += moved;
    [self showPageIndicatorForOffset:[self currentOffset]];
}

- (void)dockHoldScrolled:(UILongPressGestureRecognizer *)g {
    return; // finger magnification restored; no end-hold mode
    CGPoint p = [g locationInView:self.dock];
    if (g.state == UIGestureRecognizerStateBegan) {
        if (self.panActive || self.closeMode || self.draggingDock) return;
        CGFloat dir = [self holdDirectionAtPoint:p];
        if (dir == 0) return; // middle: close mode / dock drag as before
        self.holdScrolling = YES;
        self.suppressNextTap = YES;
        [self resetMagnificationImmediate];
        [[[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
        [self startHoldScroll:dir];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (!self.holdScrolling) return;
        CGFloat dir = [self holdDirectionAtPoint:p];
        if (dir != 0 && dir != self.holdDirection)
            [self startHoldScroll:dir]; // slid to the other end: reverse
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        if (!self.holdScrolling) return;
        self.holdScrolling = NO;
        [self stopHoldScroll];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(),
                       ^{ self.suppressNextTap = NO; });
        CGFloat page = [self pageLength];
        CGFloat target = MIN(MAX(0, round([self currentOffset] / page) * page),
                             [self maxPageOffset]);
        [self snapToOffset:target velocity:0];
        [self showPageIndicatorForOffset:target];
        [UIView animateWithDuration:0.3 delay:0.55
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self.nameLabel.alpha = 0; }
                         completion:nil];
        LCDLog(@"hold auto-scroll stop offset=%.0f", [self currentOffset]);
    }
}

- (void)stopAutoScroll {
    [self.autoScrollTimer invalidate];
    self.autoScrollTimer = nil;
    self.autoScrollSpeed = 0;
}

// While sliding, holding the finger near either end auto-scrolls the
// list so every app is reachable without breaking continuous switch.
- (void)updateAutoScrollAtPoint:(CGPoint)p {
    CGFloat dockLength = self.horizontal
        ? self.dock.bounds.size.width : self.dock.bounds.size.height;
    CGFloat axisPos = self.horizontal ? p.x : p.y;
    CGFloat zone = 64;
    CGFloat speed = 0;
    if (axisPos < zone) speed = -(zone - axisPos) * 0.22;
    else if (axisPos > dockLength - zone)
        speed = (axisPos - (dockLength - zone)) * 0.22;
    self.autoScrollSpeed = MIN(MAX(-14, speed), 14);
    if (speed == 0) { [self stopAutoScroll]; return; }
    if (self.autoScrollTimer) return;
    __weak typeof(self) weakSelf = self;
    self.autoScrollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60
        repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.autoScrollSpeed == 0) { [timer invalidate]; return; }
        [self setCurrentOffset:[self currentOffset] + self.autoScrollSpeed];
        NSInteger nearest = [self updateMagnificationAtPoint:self.lastPanPoint];
        [self liveSwitchToIndex:nearest];
    }];
}

// Page snap driven per frame: animating contentOffset in a UIView
// block computed visibility once for the target, so icons popped
// in mid-snap and the motion ignored the flick velocity.
- (void)stopSnap {
    [self.snapLink invalidate];
    self.snapLink = nil;
}

- (void)snapToOffset:(CGFloat)target velocity:(CGFloat)axisV {
    [self stopSnap];
    self.snapFrom = [self currentOffset];
    self.snapTo = target;
    CGFloat dist = fabs(target - self.snapFrom);
    if (dist < 0.5) { [self setCurrentOffset:target]; return; }
    CGFloat speed = MAX(1100, fabs(axisV));
    self.snapDuration = MIN(0.36, MAX(0.16, dist / speed + 0.10));
    self.snapStart = CACurrentMediaTime();
    self.snapLink = [CADisplayLink displayLinkWithTarget:self
                                                selector:@selector(snapTick:)];
    [self.snapLink addToRunLoop:NSRunLoop.mainRunLoop
                        forMode:NSRunLoopCommonModes];
    LCDLog(@"smooth paging snap from=%.0f to=%.0f", self.snapFrom, target);
}

- (void)snapTick:(CADisplayLink *)link {
    CGFloat t = (CACurrentMediaTime() - self.snapStart) / self.snapDuration;
    if (t >= 1) {
        [self stopSnap];
        [self setCurrentOffset:self.snapTo];
        [self prefetchIconsAroundOffset:self.snapTo];
        return;
    }
    CGFloat eased = 1 - pow(1 - t, 3); // easeOutCubic
    [self setCurrentOffset:self.snapFrom +
        (self.snapTo - self.snapFrom) * eased];
}

// Short slow slide: magnification + continuous switch of running
// apps. Easy flick or long slide along the dock: page through all
// apps (左右/上下翻页), then snap to a whole page on release.
- (void)dockPanned:(UIPanGestureRecognizer *)g {
    if (self.draggingDock) return;
    CGPoint p = [g locationInView:self.dock];
    CGPoint t = [g translationInView:self.dock];
    CGPoint v = [g velocityInView:self.dock];
    if (g.state == UIGestureRecognizerStateBegan) {
        [self stopSnap];
        LCDLog(@"finger magnification start");
        self.panActive = YES;
        self.liveIndex = -1;
        self.panScrolled = NO;
        self.panPaging = NO;
        self.panMovingDock = NO;
        self.lastPanPoint = p;
        self.panStartOffset = [self currentOffset];
        self.panPageStartOffset = self.panStartOffset;
        self.panPageStartTranslation = 0;
        self.panMoveStartRootY =
            [g locationInView:self.window.rootViewController.view].y;
        self.panMoveStartCenterY =
            self.window.bounds.size.height * self.centerYFrac;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        self.lastPanPoint = p;
        if (!self.horizontal && fabs(t.x) > 46 && fabs(t.x) > fabs(t.y) * 2) {
            BOOL towardEdge = self.onRight ? (t.x > 0) : (t.x < 0);
            if (towardEdge) {
                self.collapsed = YES;
                LCDSaveCollapsed(YES);
                [self stopAutoScroll];
                [self resetMagnification];
                [self animateLayoutSpring];
                [g setTranslation:CGPointZero inView:self.dock];
                return;
            }
        }
        // Horizontal dock: a vertical drag moves the whole dock up
        // or down freely and it rests where released (blank tap
        // still collapses it to the bead).
        if (self.horizontal && !self.panPaging &&
            (self.panMovingDock ||
             (fabs(t.y) > 24 && fabs(t.y) > fabs(t.x) * 1.5))) {
            if (!self.panMovingDock) {
                self.panMovingDock = YES;
                [self stopAutoScroll];
                [self resetMagnification];
            }
            CGFloat h = self.window.bounds.size.height;
            CGFloat rootY =
                [g locationInView:self.window.rootViewController.view].y;
            CGFloat centerY = self.panMoveStartCenterY +
                (rootY - self.panMoveStartRootY);
            centerY = MIN(MAX(88, centerY), MAX(88, h - 28));
            self.centerYFrac = centerY / h;
            [self layoutDock];
            return;
        }
        CGFloat axisT = self.horizontal ? t.x : t.y;
        CGFloat axisV = self.horizontal ? v.x : v.y;
        CGFloat crossT = self.horizontal ? t.y : t.x;
        // Easy paging entry: the old gate (velocity > 950 and
        // travel > 36) needed a hard flick, and a slower slide
        // fell through to magnification and launched on release.
        // Now a light flick (420pt/s over 18pt) or any long slide
        // (> 118pt) along the dock pages, as long as the motion is
        // mostly along the dock so collapse / move-dock gestures
        // keep working. Only when there is another page to reach.
        // Enter early: the long magnification-only dead travel
        // before paging started felt sticky, then the list lurched.
        // Finger magnification restored (owner 2026-12-24): the
        // icon under the finger enlarges and follows the hand;
        // holding near an end auto-scrolls. No paging takeover.
        if (NO && !self.panPaging && [self maxPageOffset] > 0 &&
            fabs(axisT) > fabs(crossT) * 1.2 &&
            ((fabs(axisV) > 320 && fabs(axisT) > 14) ||
             fabs(axisT) > 72)) {
            self.panPaging = YES;
            self.panScrolled = YES;
            // Capture the entry point so the list does not jump by
            // the travel already spent reaching the threshold.
            self.panPageStartOffset = [self currentOffset];
            self.panPageStartTranslation = axisT;
            [self stopAutoScroll];
            [self resetMagnificationImmediate];
            [self prefetchIconsAroundOffset:[self currentOffset]];
            LCDLog(@"smooth paging start offset=%.0f", [self currentOffset]);
        }
        if (self.panPaging) {
            // Strict 1:1 finger tracking; amplification made the
            // list run ahead of the finger and feel un-smooth.
            // The release projection still carries a flick a page.
            [self setCurrentOffset:self.panPageStartOffset -
                (axisT - self.panPageStartTranslation)];
            [self showPageIndicatorForOffset:[self currentOffset]];
            // Finger held at either end: keep auto-scrolling.
            CGFloat holdDir = [self holdDirectionAtPoint:p];
            if (holdDir != 0) [self startHoldScroll:holdDir];
            else [self stopHoldScroll];
            return;
        }
        NSInteger nearest = [self updateMagnificationAtPoint:p];
        [self updateAutoScrollAtPoint:p];
        [self liveSwitchToIndex:nearest];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.panActive = NO;
        NSInteger index = self.dragIndex;
        NSInteger live = self.liveIndex;
        BOOL moved = fabs(t.x) + fabs(t.y) > 14;
        BOOL paging = self.panPaging;
        [self stopAutoScroll];
        [self stopHoldScroll];
        [self resetMagnification];
        if (moved) {
            self.suppressNextTap = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ self.suppressNextTap = NO; });
        }
        if (self.panMovingDock) {
            // Bottom dock snaps back to the anchor on release;
            // never launch on release.
            self.panMovingDock = NO;
            CGFloat h = self.window.bounds.size.height;
            self.centerXFrac = 0.5;
            if (h > 0) self.centerYFrac = LCDockBottomCenterY(h) / h;
            LCDSaveState(self.horizontal, self.onRight,
                         self.centerXFrac, self.centerYFrac, self.collapsed);
            [self animateLayoutSpring];
            [[[UIImpactFeedbackGenerator alloc]
                initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
        } else if (paging) {
            // Snap to a whole page. Project where the flick is
            // heading so a fast swipe can cross more than one
            // page; a deliberate flick or long slide always moves
            // at least one page in its direction instead of
            // bouncing back. Cancelled gestures just settle on
            // the nearest page. Paging never launches an app.
            CGFloat page = [self pageLength];
            CGFloat maxOffset = [self maxPageOffset];
            CGFloat axisT = self.horizontal ? t.x : t.y;
            CGFloat axisV = self.horizontal ? v.x : v.y;
            CGFloat projected = [self currentOffset];
            if (g.state == UIGestureRecognizerStateEnded)
                projected -= axisV * 0.16;
            CGFloat target = round(projected / page) * page;
            if (g.state == UIGestureRecognizerStateEnded &&
                (fabs(axisT) > 54 || fabs(axisV) > 650)) {
                CGFloat startPage =
                    round(self.panStartOffset / page) * page;
                if (axisT < 0 || (axisT == 0 && axisV < 0))
                    target = MAX(target, startPage + page);
                else if (axisT > 0 || (axisT == 0 && axisV > 0))
                    target = MIN(target, startPage - page);
            }
            target = MIN(MAX(0, target), maxOffset);
            [self snapToOffset:target
                      velocity:(g.state == UIGestureRecognizerStateEnded
                                ? axisV : 0)];
            [self showPageIndicatorForOffset:target];
            [UIView animateWithDuration:0.3 delay:0.55
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{ self.nameLabel.alpha = 0; }
                             completion:nil];
            [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
            LCDLog(@"smooth paging snap target=%.0f", target);
        } else if (g.state == UIGestureRecognizerStateEnded && moved &&
                   index >= 0 && index < (NSInteger)self.buttons.count &&
                   !self.collapsed && index != live) {
            if (index < (NSInteger)self.apps.count) {
                [self launchApp:self.apps[index]];
                [self collapseDock];
            } else [self goHome];
        } else if (g.state == UIGestureRecognizerStateEnded && live >= 0 &&
                   live < (NSInteger)self.apps.count) {
            // Slide-switch landed on a running app: fullscreen, bead only.
            if (self.apps[live].uuid.length)
                self.lastOpenedUUID = self.apps[live].uuid;
            [self collapseDock];
            [self ensureFullscreenFront];
        }
        self.panPaging = NO;
        // Paging changed only the offset; a full relayout here
        // hitched right as the snap started.
        if (!paging) [self layoutDock];
    }
}

- (void)start {
    if ([self isHostProcess]) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            LCDockRequestCallback,
            (__bridge CFStringRef)LCDRequestNotification,
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    [self install];
    [self processLaunchRequest];
    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            // Show immediately if this is the dock scene; install
            // (coalesced) only rebuilds/refreshes afterwards.
            [self updateOwnerVisibility];
            [self install];
        }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [self updateOwnerVisibility];
            [self install];
        }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidDisconnectNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (self.window && note.object == self.window.windowScene)
                [self install];
        }];
    // Hide + relinquish SYNCHRONOUSLY on deactivation / resign /
    // background, before this process can be suspended with its
    // bead still composited over the next app (duplicate bead at
    // a stale position). No dispatch_async, no waiting for the
    // 0.5s timer that may never fire again. Showing is the
    // opposite: only updateOwnerVisibility, only when this dock
    // scene is ForegroundActive and no other owner holds claim.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [self hideDockForHandover:@"resign active"];
        }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [self hideDockForHandover:@"app background"];
        }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneWillDeactivateNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (self.window && note.object == self.window.windowScene)
                [self hideDockForHandover:@"scene deactivate"];
            else
                [self updateOwnerVisibility];
        }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidEnterBackgroundNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (self.window && note.object == self.window.windowScene)
                [self hideDockForHandover:@"scene background"];
            else
                [self updateOwnerVisibility];
        }];
    LCDLog(@"start single-task mode host=%d bundle=%@", [self isHostProcess],
           NSBundle.mainBundle.bundleIdentifier ?: @"");
    // Ownership check: only the ForegroundActive process shows
    // and refreshes its claim; everyone else stays hidden. Also
    // the self-heal path if a handover hide happened but the
    // launch failed and this scene is still active.
    [self updateOwnerVisibility];
    self.ownerTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
        repeats:YES block:^(NSTimer *timer) {
        [self updateOwnerVisibility];
        if (self.panActive || self.snapLink || self.holdLink) return;
        [self syncFromSharedState];
        [self ensureFullscreenFront];
        // Keep running x badges current in every process (guest
        // docks only re-read the shared running set here; without
        // this a closed app's x stayed until the 60s scan).
        if (!self.collapsed && self.buttons.count)
            [self updateRunningIndicators];
    }];
    [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *timer) {
        if (!self.window) { [self install]; return; }
        if (self.draggingDock || self.panActive) return;
        NSDictionary *st = LCDLoadState();
        if (st) {
            BOOL h = [st[@"horizontal"] boolValue];
            BOOL r = [st[@"onRight"] boolValue];
            double cx = [st[@"centerX"] doubleValue];
            double cy = LCDHealedCenterY(h, [st[@"centerY"] doubleValue],
                                         [st[@"version"] integerValue]);
            if (h != self.horizontal || r != self.onRight ||
                fabs(cx - self.centerXFrac) > 0.001 ||
                fabs(cy - self.centerYFrac) > 0.001) {
                self.horizontal = h; self.onRight = r;
                if (cx > 0 && cx <= 1) self.centerXFrac = cx;
                if (cy > 0 && cy <= 1) self.centerYFrac = cy;
                [self layoutDock];
            }
        }
        if ([self isHostProcess]) [self processLaunchRequest];
        // Guests with a collapsed bead do not need a periodic full
        // scan; every running guest doing one added memory pressure
        // exactly when switching launched another guest.
        if (![self isHostProcess] && self.collapsed && self.buttons.count) {
            [self updateRunningIndicators];
            return;
        }
        [self scanAppsAsync:^(BOOL changed) {
            if (changed) [self rebuild];
            else { [self updateRunningIndicators]; [self layoutDock]; }
        }];
    }];
}

@end

__attribute__((constructor))
static void LCDockInit(void) {
    LCDInstallAppInfoTracker();
    dispatch_async(dispatch_get_main_queue(), ^{
        // Only inside LiveContainer (host or guest): LC API class must exist.
        if (!NSClassFromString(@"LCSharedUtils") && !getenv("LC_HOME_PATH")) return;
        NSString *exe = NSBundle.mainBundle.executablePath ?: @"";
        if ([exe containsString:@".appex/"]) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC) /* bead-fast */),
                       dispatch_get_main_queue(), ^{
            @try { [[LCDockController shared] start]; } @catch (__unused NSException *e) {}
        });
    });
}
