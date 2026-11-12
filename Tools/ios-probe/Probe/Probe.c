#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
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
    for (int i = 0; i < 6 && count == 0; i++) {   // the USB list fills on the main run loop
        rc = detect(0x1, 0, 0, &count);
        say("Detect USB try %d rc %ld count %ld", i + 1, rc, count);
        if (count == 0) sleep(2);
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
