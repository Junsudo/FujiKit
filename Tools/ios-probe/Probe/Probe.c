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

const char *fx_probe(const char *dir) {
    out[0] = 0;
    char p[1024];
    const char *names[] = {"FTLPTPIP.dylib", "FTLPTP.dylib", "FF0021API.bundle/Contents/MacOS/FF0021API", "XAPI.bundle/Contents/MacOS/XAPI"};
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
