// Drive ImageCaptureCore's ICDeviceBrowser directly, bypassing the Fuji SDK, to
// settle whether iOS hands this app a USB PTP camera at all.
//
// Everything runs on the MAIN thread and nothing blocks it: the browser, its
// delegate callbacks and the authorization completions all arrive through the
// main run loop. (The previous version ran on a background thread and blocked
// it, and no completion ever arrived.) ImageCaptureCore has no iOS headers, so
// classes are looked up by name, and every delegate selector the framework asks
// about or calls is logged, so a silent framework is told apart from an empty bus.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

@interface ICProbe : NSObject
@property(nonatomic, strong) NSMutableArray<NSString *> *lines;
@property(nonatomic, strong) id browser;
@property(nonatomic, strong) NSDate *t0;
@end

@implementation ICProbe

- (void)log:(NSString *)s {
    NSString *line = [NSString stringWithFormat:@"[%5.1fs] %@", -[self.t0 timeIntervalSinceNow], s];
    @synchronized (self) { [self.lines addObject:line]; }
    NSLog(@"ICPROBE %@", line);
}

// Which delegate methods does the framework look for? Logged once per selector.
- (BOOL)respondsToSelector:(SEL)sel {
    BOOL r = [super respondsToSelector:sel];
    NSString *n = NSStringFromSelector(sel);
    if (self.lines && ([n hasPrefix:@"device"] || [n containsString:@"Browser"])) {
        static NSMutableSet *asked; static dispatch_once_t once;
        dispatch_once(&once, ^{ asked = [NSMutableSet set]; });
        BOOL fresh = NO;
        @synchronized (asked) { if (![asked containsObject:n]) { [asked addObject:n]; fresh = YES; } }
        if (fresh) [self log:[NSString stringWithFormat:@"framework asks delegate for %@ -> %@", n, r ? @"yes" : @"no"]];
    }
    return r;
}

- (void)deviceBrowser:(id)browser didAddDevice:(id)device moreComing:(BOOL)more {
    NSString *name = @"?", *type = @"?";
    @try { name = [device valueForKey:@"name"] ?: @"(nil)"; } @catch (__unused id e) {}
    @try { type = [[device valueForKey:@"type"] description] ?: @"?"; } @catch (__unused id e) {}
    BOOL ptp = [device respondsToSelector:NSSelectorFromString(@"requestSendPTPCommand:outData:completion:")];
    [self log:[NSString stringWithFormat:@"DID ADD DEVICE name=%@ type=%@ ptpPassthrough=%@ more=%d", name, type, ptp ? @"yes" : @"no", more]];
}
- (void)deviceBrowser:(id)browser didRemoveDevice:(id)device moreGoing:(BOOL)more { [self log:@"did remove device"]; }
- (void)deviceBrowserDidEnumerateLocalDevices:(id)browser { [self log:@"DID ENUMERATE LOCAL DEVICES (initial enumeration finished)"]; }
- (void)deviceBrowser:(id)browser deviceDidChangeName:(id)device { [self log:@"device did change name"]; }
- (void)deviceBrowser:(id)browser deviceDidChangeSharingState:(id)device { [self log:@"device did change sharing state"]; }
- (void)deviceBrowser:(id)browser requestsSelectDevice:(id)device { [self log:@"requests select device"]; }

- (void)start {
    self.t0 = [NSDate date];
    self.lines = [NSMutableArray array];
    [self log:[NSString stringWithFormat:@"main thread: %@", [NSThread isMainThread] ? @"yes" : @"NO"]];
    Class B = NSClassFromString(@"ICDeviceBrowser");
    if (!B) { [self log:@"ICDeviceBrowser class not found"]; return; }
    self.browser = [[B alloc] init];
    for (NSString *k in @[@"controlAuthorizationStatus", @"contentsAuthorizationStatus"]) {
        id v = nil; @try { v = [self.browser valueForKey:k]; } @catch (__unused id e) {}
        [self log:[NSString stringWithFormat:@"%@ = %@", k, v ?: @"(none)"]];
    }
    [self.browser setValue:self forKey:@"delegate"];
    // iOS default mask: do not set browsedDeviceTypeMask (it may be unavailable or
    // restricted on iOS). Report what the default is instead.
    @try { [self log:[NSString stringWithFormat:@"default browsedDeviceTypeMask = %@", [self.browser valueForKey:@"browsedDeviceTypeMask"]]]; } @catch (id e) { [self log:[NSString stringWithFormat:@"browsedDeviceTypeMask unreadable: %@", e]]; }
    for (NSString *sel in @[@"requestControlAuthorizationWithCompletion:", @"requestContentsAuthorizationWithCompletion:"]) {
        SEL s = NSSelectorFromString(sel);
        if (![self.browser respondsToSelector:s]) { [self log:[NSString stringWithFormat:@"no %@", sel]]; continue; }
        __weak ICProbe *weak = self;
        void (^done)(id) = ^(id status) { [weak log:[NSString stringWithFormat:@"%@ completion: %@ (main=%d)", sel, status, [NSThread isMainThread]]]; };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [self.browser performSelector:s withObject:done];
#pragma clang diagnostic pop
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [self.browser performSelector:NSSelectorFromString(@"start")];
#pragma clang diagnostic pop
    [self log:@"browser started"];
}

- (void)dumpObject:(id)o label:(NSString *)label depth:(int)depth {
    if (!o || depth > 1) return;
    unsigned n = 0; Ivar *iv = class_copyIvarList([o class], &n);
    [self log:[NSString stringWithFormat:@"%@ <%@> ivars %u", label, NSStringFromClass([o class]), n]];
    for (unsigned i = 0; i < n; i++) {
        const char *nm = ivar_getName(iv[i]), *ty = ivar_getTypeEncoding(iv[i]);
        NSString *val = @"";
        if (ty && ty[0] == '@') { id v = object_getIvar(o, iv[i]); val = [[v description] substringToIndex:MIN((NSUInteger)160, [[v description] length])] ?: @"nil";
            if (v && depth == 0 && [NSStringFromClass([v class]) hasPrefix:@"IC"]) [self dumpObject:v label:[NSString stringWithFormat:@"  %s", nm] depth:depth + 1]; }
        else if (ty && (ty[0] == 'B' || ty[0] == 'c' || ty[0] == 'i' || ty[0] == 'I' || ty[0] == 'q' || ty[0] == 'Q')) {
            ptrdiff_t off = ivar_getOffset(iv[i]); long long x = 0; memcpy(&x, (char *)(__bridge void *)o + off, ty[0] == 'q' || ty[0] == 'Q' ? 8 : (ty[0] == 'i' || ty[0] == 'I' ? 4 : 1)); val = [NSString stringWithFormat:@"%lld", x]; }
        [self log:[NSString stringWithFormat:@"    %s (%s) = %@", nm, ty ?: "?", val]];
    }
    free(iv);
}

- (NSString *)report {
    [self dumpObject:self.browser label:@"browser" depth:0];
    // Which ImageCaptureCore classes exist on this iOS, and what ICDeviceBrowser can do.
    Dl_info info; if (dladdr((__bridge void *)NSClassFromString(@"ICDeviceBrowser"), &info) && info.dli_fname) {
        unsigned cn = 0; const char **names = objc_copyClassNamesForImage(info.dli_fname, &cn);
        NSMutableArray *a = [NSMutableArray array]; for (unsigned i = 0; i < cn; i++) [a addObject:@(names[i])]; free(names);
        [a sortUsingSelector:@selector(compare:)];
        [self log:[NSString stringWithFormat:@"ImageCaptureCore classes (%u): %@", cn, [a componentsJoinedByString:@" "]]];
    }
    unsigned mn = 0; Method *ms = class_copyMethodList(NSClassFromString(@"ICDeviceBrowser"), &mn);
    NSMutableArray *sels = [NSMutableArray array]; for (unsigned i = 0; i < mn; i++) [sels addObject:NSStringFromSelector(method_getName(ms[i]))]; free(ms);
    [sels sortUsingSelector:@selector(compare:)];
    [self log:[NSString stringWithFormat:@"ICDeviceBrowser methods (%u): %@", mn, [sels componentsJoinedByString:@" "]]];
    id devs = nil; @try { devs = [self.browser valueForKey:@"devices"]; } @catch (__unused id e) {}
    BOOL browsing = NO; @try { browsing = [[self.browser valueForKey:@"browsing"] boolValue]; } @catch (__unused id e) {}
    [self log:[NSString stringWithFormat:@"report: browsing=%d devices=%lu", browsing, (unsigned long)[devs count]]];
    @synchronized (self) { return [self.lines componentsJoinedByString:@"\n"]; }
}
@end

static ICProbe *probe;
// Call on the main thread; returns immediately.
void ic_start(void) { probe = [ICProbe new]; [probe start]; }
// Call on the main thread after giving the run loop time.
const char *ic_report(void) {
    static char buf[16384];
    NSString *s = probe ? [probe report] : @"ic_start was not called";
    strlcpy(buf, [s UTF8String] ?: "", sizeof buf);
    return buf;
}

// Clears this app's ImageCaptureCore control and contents authorization so the
// next request asks again. Main thread. Writes the outcome to *out.
static char resetBuf[1024];
const char *ic_reset_result(void) { return resetBuf; }
void ic_reset(void) {
    strlcpy(resetBuf, "reset requested", sizeof resetBuf);
    Class B = NSClassFromString(@"ICDeviceBrowser");
    if (!B) { strlcpy(resetBuf, "ICDeviceBrowser class not found", sizeof resetBuf); return; }
    static id b; b = [[B alloc] init];
    for (NSString *sel in @[@"resetControlAuthorizationWithCompletion:", @"resetContentsAuthorizationWithCompletion:"]) {
        SEL s = NSSelectorFromString(sel);
        if (![b respondsToSelector:s]) { NSString *m = [NSString stringWithFormat:@"%s\nno %@", resetBuf, sel]; strlcpy(resetBuf, m.UTF8String, sizeof resetBuf); continue; }
        void (^done)(id) = ^(id status) {
            NSString *m = [NSString stringWithFormat:@"%s\n%@ -> %@", resetBuf, sel, status];
            strlcpy(resetBuf, m.UTF8String, sizeof resetBuf);
        };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [b performSelector:s withObject:done];
#pragma clang diagnostic pop
    }
}

// True once the delegate has been told of a device. Cheap: no dump, no log lines.
int ic_found(void) {
    if (!probe) return 0;
    @synchronized (probe) { for (NSString *l in probe.lines) if ([l containsString:@"DID ADD DEVICE"]) return 1; }
    return 0;
}

// Devices the browser holds right now; -1 before ic_start.
int ic_count(void) {
    if (!probe) return -1;
    id devs = nil; @try { devs = [probe.browser valueForKey:@"devices"]; } @catch (__unused id e) {}
    return (int)[devs count];
}
