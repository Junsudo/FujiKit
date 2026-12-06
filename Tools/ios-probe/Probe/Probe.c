#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include "Probe.h"

static char out[16384];
static void say(const char *fmt, ...) {
    char line[1024];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    strlcat(out, line, sizeof out); strlcat(out, "\n", sizeof out);
    fprintf(stderr, "PROBE %s\n", line);
}

// What XAPI does to reach a model module: CFBundleCreate on the .bundle folder,
// then a function pointer by name. Run before anything else; needs no camera.
static void cf_check(const char *dir, const char *name) {
    char p[1024]; snprintf(p, sizeof p, "%s/%s", dir, name);
    CFURLRef u = CFURLCreateFromFileSystemRepresentation(0, (const UInt8 *)p, strlen(p), true);
    CFBundleRef b = CFBundleCreate(0, u);
    if (!b) { say("CFBundleCreate %s: NULL", name); CFRelease(u); return; }
    CFURLRef ex = CFBundleCopyExecutableURL(b);
    char ep[1024] = "(none)";
    if (ex) { CFURLGetFileSystemRepresentation(ex, true, (UInt8 *)ep, sizeof ep); CFRelease(ex); }
    say("CFBundle %s: executable %s", name, ep);
    Boolean loaded = CFBundleLoadExecutable(b);
    say("  LoadExecutable %s, IsExecutableLoaded %s", loaded ? "yes" : "no", CFBundleIsExecutableLoaded(b) ? "yes" : "no");
    void *fp = CFBundleGetFunctionPointerForName(b, CFSTR("SDK_StartLiveView"));
    void *fi = CFBundleGetFunctionPointerForName(b, CFSTR("XSDK_APICode2APIInfo"));
    say("  SDK_StartLiveView %s, XSDK_APICode2APIInfo %s", fp ? "found" : "NULL", fi ? "found" : "NULL");
    CFRelease(u);
}

const char *fx_probe(const char *dir) {
    out[0] = 0;
    char p[1024];
    cf_check(dir, "FF0021API.bundle");
    const char *names[] = {"FTLPTPIP.dylib", "FTLPTP.dylib", "FF0021API.bundle/FF0021API", "XAPI.bundle/Contents/MacOS/XAPI"};
    void *x = 0;
    for (int i = 0; i < 4; i++) {
        snprintf(p, sizeof p, "%s/%s", dir, names[i]);
        void *h = dlopen(p, RTLD_NOW);
        say("dlopen %s: %s", names[i], h ? "ok" : dlerror());
        if (i == 3) x = h;
    }
    if (!x) return out;
    long (*init)(void *) = dlsym(x, "XSDK_Init");
    long (*err)(void *, long *, long *) = dlsym(x, "XSDK_GetErrorNumber");
    long (*detect)(long, const char *, const char *, long *) = dlsym(x, "XSDK_Detect");
    long (*openex)(const char *, void **, long *, void *) = dlsym(x, "XSDK_OpenEx");
    long (*closecam)(void *) = dlsym(x, "XSDK_Close");
    long (*getiso)(void *, long *) = dlsym(x, "XSDK_GetSensitivity");
    long (*fin)(void) = dlsym(x, "XSDK_Exit");
    long a = 0, e = 0, rc = init(0);
    say("XSDK_Init rc %ld", rc);
    long count = 0;
    // ICDeviceBrowser delivers its device-found callbacks on the run loop of
    // the thread that drives it. A bare sleep never lets them fire, so pump
    // this thread's run loop between tries instead.
    for (int i = 0; i < 8 && count == 0; i++) {
        rc = detect(0x1, 0, 0, &count);
        say("Detect USB try %d rc %ld count %ld", i + 1, rc, count);
        if (count == 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.5, false);
    }
    if (count > 0) {
        void *cam = 0; long mode = 0;
        rc = openex("ENUM:0", &cam, &mode, 0);
        if (rc != 0) { err(cam, &a, &e); say("OpenEx rc %ld api 0x%lx err 0x%lx", rc, a, e); }
        else {
            say("OpenEx ok, camera mode %ld", mode);
            long iso = 0; rc = getiso(cam, &iso);
            if (rc != 0) { err(cam, &a, &e); say("GetSensitivity rc %ld err 0x%lx", rc, e); } else say("ISO %ld", iso);
            say("Close rc %ld", closecam(cam));
        }
    }
    say("XSDK_Exit rc %ld", fin());
    return out;
}

// IORegistry: is the camera physically enumerated on the phone's USB bus, and
// with what interface class? IOKit has no public iOS headers, so resolve the
// handful of calls at run time. A sandbox refusal is reported, not hidden.
#include <CoreFoundation/CoreFoundation.h>
static char iobuf[8192];
static void iosay(const char *fmt, ...) {
    char line[512]; va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    strlcat(iobuf, line, sizeof iobuf); strlcat(iobuf, "\n", sizeof iobuf);
}
static long cfnum(CFTypeRef v) { long n = -1; if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberLongType, &n); return n; }
static void cfstr(CFTypeRef v, char *out, size_t len) { out[0] = 0; if (v && CFGetTypeID(v) == CFStringGetTypeID()) CFStringGetCString(v, out, len, kCFStringEncodingUTF8); }

const char *io_probe(void) {
    iobuf[0] = 0;
    void *iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!iok) { iosay("IOKit: %s", dlerror()); return iobuf; }
    CFMutableDictionaryRef (*matching)(const char *) = dlsym(iok, "IOServiceMatching");
    int (*getServices)(unsigned, CFDictionaryRef, unsigned *) = dlsym(iok, "IOServiceGetMatchingServices");
    unsigned (*next)(unsigned) = dlsym(iok, "IOIteratorNext");
    CFTypeRef (*prop)(unsigned, CFStringRef, CFAllocatorRef, unsigned) = dlsym(iok, "IORegistryEntryCreateCFProperty");
    int (*release)(unsigned) = dlsym(iok, "IOObjectRelease");
    if (!matching || !getServices || !next || !prop || !release) { iosay("IOKit: missing symbols"); return iobuf; }
    const char *classes[] = {"IOUSBHostDevice", "IOUSBDevice", "IOUSBHostInterface"};
    for (int c = 0; c < 3; c++) {
        unsigned it = 0;
        int kr = getServices(0, matching(classes[c]), &it);
        if (kr != 0) { iosay("%s: IOServiceGetMatchingServices kr 0x%x (sandbox?)", classes[c], kr); continue; }
        int n = 0; unsigned e;
        while ((e = next(it))) {
            n++;
            CFTypeRef vid = prop(e, CFSTR("idVendor"), 0, 0), pid = prop(e, CFSTR("idProduct"), 0, 0);
            CFTypeRef cls = prop(e, CFSTR("bInterfaceClass"), 0, 0), sub = prop(e, CFSTR("bInterfaceSubClass"), 0, 0);
            CFTypeRef name = prop(e, CFSTR("USB Product Name"), 0, 0);
            char nm[128]; cfstr(name, nm, sizeof nm);
            iosay("%s #%d vid 0x%04lx pid 0x%04lx class %ld/%ld %s%s", classes[c], n, cfnum(vid), cfnum(pid), cfnum(cls), cfnum(sub), nm,
                  cfnum(vid) == 0x04cb ? "   <-- FUJIFILM" : "");
            if (vid) CFRelease(vid); if (pid) CFRelease(pid); if (cls) CFRelease(cls); if (sub) CFRelease(sub); if (name) CFRelease(name);
            release(e);
        }
        iosay("%s: %d entries", classes[c], n);
        release(it);
    }
    return iobuf;
}

// Number of IOUSBHostDevice entries right now; -1 if IOKit is unreachable.
int io_count(void) {
    static void *iok; if (!iok) iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!iok) return -1;
    CFMutableDictionaryRef (*matching)(const char *) = dlsym(iok, "IOServiceMatching");
    int (*getServices)(unsigned, CFDictionaryRef, unsigned *) = dlsym(iok, "IOServiceGetMatchingServices");
    unsigned (*next)(unsigned) = dlsym(iok, "IOIteratorNext");
    int (*release)(unsigned) = dlsym(iok, "IOObjectRelease");
    if (!matching || !getServices || !next || !release) return -1;
    unsigned it = 0;
    if (getServices(0, matching("IOUSBHostDevice"), &it) != 0) return -1;
    int n = 0; unsigned e;
    while ((e = next(it))) { n++; release(e); }
    release(it);
    return n;
}

// ---------------------------------------------------------------------------
// Network: what the SDK's wireless side sees on this phone.
//
// FTLPTPIP's getNicInfo (disassembled) walks getifaddrs and keeps an entry only
// if its name starts with "en" and it is AF_INET, then reads address, netmask
// and broadcast with inet_ntop and marks Wi-Fi by SIOCGIFMEDIA. A Personal
// Hotspot's interface is not named en*, so the SDK would not see it.
// nic_hook(1) rebinds FTLPTPIP's own getifaddrs import to a wrapper that adds a
// copy of each IPv4 bridge* entry under the name "en99", so the SDK binds to
// the hotspot address itself.
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <sys/mman.h>
#include <stdlib.h>

static char netbuf[16384];
static void netsay(const char *fmt, ...) {
    char line[512];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    strlcat(netbuf, line, sizeof netbuf); strlcat(netbuf, "\n", sizeof netbuf);
}
static const char *v4(const struct sockaddr *a, char *b) {
    if (!a || a->sa_family != AF_INET) return "-";
    return inet_ntop(AF_INET, &((const struct sockaddr_in *)a)->sin_addr, b, 64);
}

static int hook_on;
/* Which interface the en99 alias copies: "bridge" (the hotspot itself) or
   "lo0", so the SDK listens on 127.0.0.1 and the app's relay owns the hotspot
   address, as the Mac app does with its en0 alias. */
static char alias_src[16] = "bridge";
void nic_alias(const char *src) { strlcpy(alias_src, src, sizeof alias_src); }
static int (*real_getifaddrs)(struct ifaddrs **);
static int fake_getifaddrs(struct ifaddrs **out) {
    int r = getifaddrs(out);
    if (r != 0 || !hook_on) return r;
    struct ifaddrs *tail = *out; while (tail && tail->ifa_next) tail = tail->ifa_next;
    for (struct ifaddrs *i = *out; i; i = i->ifa_next) {
        if (strncmp(i->ifa_name, alias_src, strlen(alias_src)) != 0 || !i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        // Leaked on purpose: freeifaddrs frees the list's own block only, and
        // these few bytes live as long as the process.
        struct ifaddrs *c = calloc(1, sizeof *c);
        struct sockaddr_in *a = calloc(3, sizeof(struct sockaddr_in));
        memcpy(&a[0], i->ifa_addr, sizeof a[0]);
        if (i->ifa_netmask) memcpy(&a[1], i->ifa_netmask, sizeof a[1]);
        else { a[1].sin_len = sizeof a[1]; a[1].sin_family = AF_INET; a[1].sin_addr.s_addr = htonl(0xFFFFFFF0); }
        a[2] = a[0];
        a[2].sin_addr.s_addr = a[0].sin_addr.s_addr | ~a[1].sin_addr.s_addr;   // broadcast
        c->ifa_name = "en99";
        c->ifa_flags = i->ifa_flags | IFF_BROADCAST;
        c->ifa_addr = (struct sockaddr *)&a[0];
        c->ifa_netmask = (struct sockaddr *)&a[1];
        c->ifa_dstaddr = (struct sockaddr *)&a[2];
        tail->ifa_next = c; tail = c;
    }
    // Apple's freeifaddrs frees the list's single block; the appended nodes
    // are separate allocations it never touches.
    return r;
}

// Rebinds one imported symbol inside one loaded image (fishhook's method:
// the indirect symbol table over __la_symbol_ptr and __got).
static int rebind(const char *imageSuffix, const char *symbol, void *replacement, void **original) {
    int done = 0;
    for (uint32_t k = 0; k < _dyld_image_count(); k++) {
        const char *name = _dyld_get_image_name(k);
        if (!name || !strstr(name, imageSuffix)) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(k);
        intptr_t slide = _dyld_get_image_vmaddr_slide(k);
        const struct load_command *lc = (const void *)(mh + 1);
        const struct segment_command_64 *linkedit = NULL;
        const struct symtab_command *st = NULL; const struct dysymtab_command *dy = NULL;
        for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
            if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, "__LINKEDIT")) linkedit = (const void *)lc;
            if (lc->cmd == LC_SYMTAB) st = (const void *)lc;
            if (lc->cmd == LC_DYSYMTAB) dy = (const void *)lc;
        }
        if (!linkedit || !st || !dy) continue;
        uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
        const struct nlist_64 *syms = (const void *)(base + st->symoff);
        const char *strs = (const char *)(base + st->stroff);
        const uint32_t *indirect = (const void *)(base + dy->indirectsymoff);
        lc = (const void *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
            if (lc->cmd != LC_SEGMENT_64) continue;
            const struct segment_command_64 *seg = (const void *)lc;
            const struct section_64 *sec = (const void *)(seg + 1);
            for (uint32_t j = 0; j < seg->nsects; j++, sec++) {
                uint32_t type = sec->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                void **ptrs = (void **)((uintptr_t)slide + sec->addr);
                for (uint64_t n = 0; n < sec->size / sizeof(void *); n++) {
                    uint32_t idx = indirect[sec->reserved1 + n];
                    if (idx == INDIRECT_SYMBOL_ABS || idx == INDIRECT_SYMBOL_LOCAL || (idx & INDIRECT_SYMBOL_LOCAL)) continue;
                    const char *s = strs + syms[idx].n_un.n_strx;
                    if (s[0] != '_' || strcmp(s + 1, symbol) != 0) continue;
                    uintptr_t page = (uintptr_t)&ptrs[n] & ~(uintptr_t)(getpagesize() - 1);
                    mprotect((void *)page, getpagesize(), PROT_READ | PROT_WRITE);
                    if (original && !*original && type == S_NON_LAZY_SYMBOL_POINTERS) *original = ptrs[n];
                    ptrs[n] = replacement;
                    done++;
                }
            }
        }
    }
    return done;
}

// getNicInfo then asks SIOCGIFMEDIA of each name and drops one the kernel
// does not know. For the alias, answer as Wi-Fi (IFM_IEEE80211 in ifm_current).
// ioctl is variadic: on Apple arm64 its third argument is on the stack, so the
// wrapper must be variadic too.
#include <sys/ioctl.h>
/* iOS's SDK ships neither net/if_media.h nor SIOCGIFMEDIA; the values are
   macOS's, and the request number is the one getNicInfo passes (0xc02c6938). */
#define FX_SIOCGIFMEDIA 0xc02c6938UL
struct fx_ifmediareq { char ifm_name[16]; int ifm_current, ifm_mask, ifm_status, ifm_active, ifm_count; int *ifm_ulist; };
#define FX_IFM_IEEE80211 0x80
#define FX_IFM_AVALID 0x1
#define FX_IFM_ACTIVE 0x2
static int fake_ioctl(int fd, unsigned long request, ...) {
    va_list ap; va_start(ap, request); void *arg = va_arg(ap, void *); va_end(ap);
    if (hook_on && request == FX_SIOCGIFMEDIA && arg && strncmp(((struct fx_ifmediareq *)arg)->ifm_name, "en99", 4) == 0) {
        struct fx_ifmediareq *m = arg;
        m->ifm_current = m->ifm_active = FX_IFM_IEEE80211;
        m->ifm_status = FX_IFM_AVALID | FX_IFM_ACTIVE;
        return 0;
    }
    return ioctl(fd, request, arg);
}

int nic_hook(int on) {
    hook_on = on;
    static int patched;
    // Until it has worked: before FTLPTPIP is loaded there is nothing to patch.
    if (patched < 2) {
        patched = rebind("FTLPTPIP.dylib", "getifaddrs", (void *)fake_getifaddrs, (void **)&real_getifaddrs);
        patched += rebind("FTLPTPIP.dylib", "ioctl", (void *)fake_ioctl, NULL);
    }
    return patched;
}

typedef struct { char name[8]; char ip[16]; char mask[16]; char bcast[16]; int type; } nic_t;   // 0x3c, as getNicInfo fills it

const char *net_probe(const char *dir) {
    netbuf[0] = 0;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) { netsay("getifaddrs failed"); return netbuf; }
    netsay("=== getifaddrs (IPv4 and named interfaces) ===");
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        char a[64], m[64], b[64];
        netsay("%-10s %-15s mask %-15s bcast %-15s flags 0x%x%s", i->ifa_name, v4(i->ifa_addr, a), v4(i->ifa_netmask, m),
               v4(i->ifa_dstaddr, b), i->ifa_flags, strncmp(i->ifa_name, "en", 2) == 0 ? "   (SDK takes en*)" : "");
    }
    freeifaddrs(list);
    char p[1024]; snprintf(p, sizeof p, "%s/FTLPTPIP.dylib", dir);
    void *h = dlopen(p, RTLD_NOW);
    int (*nic)(int *, nic_t *) = h ? dlsym(h, "_Z10getNicInfoPiP13_NICS_DEVINFO") : NULL;
    if (!nic) { netsay("getNicInfo not found: %s", h ? "no symbol" : dlerror()); return netbuf; }
    for (int pass = 0; pass < 2; pass++) {
        int patched = nic_hook(pass);
        nic_t *n = calloc(64, sizeof(nic_t) + 64);   // room beyond 0x3c each, as with every SDK getter
        int count = 0;
        int r = nic(&count, (nic_t *)n);
        netsay("\n=== SDK getNicInfo, %s (rc %d, %d interfaces) ===", pass ? "with the en99 alias of bridge*" : "as is", r, count);
        if (pass) netsay("(getifaddrs imports rebound in FTLPTPIP: %d)", patched);
        for (int i = 0; i < count && i < 64; i++) {
            const unsigned char *e = (const unsigned char *)n + i * 0x3c;
            netsay("%-8.8s ip %-15.16s mask %-15.16s bcast %-15.16s %s", e, e + 8, e + 0x18, e + 0x28,
                   *(const int *)(e + 0x38) == 1 ? "Wi-Fi" : "not Wi-Fi");   /* getNicInfo: 1 when SIOCGIFMEDIA says IEEE 802.11, else 2 */
        }
        free(n);
    }
    nic_hook(0);
    return netbuf;
}

// ---------------------------------------------------------------------------
// Detect returns as soon as the camera is answered. The SDK's Detect waits out
// its whole window (5 to 10 s) even after the camera has been accepted; it
// measures that window with time()/gettimeofday(). While a Detect runs, its
// send() of "HTTP/1.1 200 OK" (the answer to the camera's NOTIFY) marks the
// camera as found, and from then on those clocks read two minutes ahead, so the
// SDK's own timeout ends the wait. Only during a Detect; never otherwise.
#include <sys/time.h>
#include <sys/socket.h>
#include <time.h>
static volatile int fast_active, fast_fired;
static const long fast_skip = 120;
static ssize_t fake_send(int fd, const void *buf, size_t len, int flags) {
    if (fast_active && len >= 15 && memcmp(buf, "HTTP/1.1 200 OK", 15) == 0) fast_fired = 1;
    return send(fd, buf, len, flags);
}
static time_t fake_time(time_t *out) {
    time_t now = time(NULL) + ((fast_active && fast_fired) ? fast_skip : 0);
    if (out) *out = now;
    return now;
}
static int fake_gettimeofday(struct timeval *tv, void *tz) {
    int r = gettimeofday(tv, tz);
    if (r == 0 && tv && fast_active && fast_fired) tv->tv_sec += fast_skip;
    return r;
}
int detect_fast_hook(void) {
    static int patched;
    if (patched < 3) {
        patched = rebind("FTLPTPIP.dylib", "send", (void *)fake_send, NULL);
        patched += rebind("FTLPTPIP.dylib", "time", (void *)fake_time, NULL);
        patched += rebind("FTLPTPIP.dylib", "gettimeofday", (void *)fake_gettimeofday, NULL);
    }
    return patched;
}
void detect_fast(int on) { fast_fired = 0; fast_active = on; }
int detect_fast_fired(void) { return fast_fired; }
