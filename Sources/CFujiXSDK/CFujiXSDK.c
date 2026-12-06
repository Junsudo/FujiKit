#include <mach-o/dyld.h>
#include <stdlib.h>
#include "CFujiXSDK.h"
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

static void *lib;

typedef long (*f_init)(void *);
typedef long (*f_void)(void);
typedef long (*f_detect)(long, char *, char *, long *);
typedef long (*f_open)(char *, void **, long *, void *);
typedef long (*f_h)(void *);
typedef long (*f_err)(void *, long *, long *);
typedef long (*f_devinfo)(void *, FXDeviceInformation *);
typedef long (*f_hl)(void *, long);
typedef long (*f_hp)(void *, long *);
typedef long (*f_hpp)(void *, long *, long *);
typedef long (*f_hppp)(void *, long *, long *, long *);
typedef long (*f_hll)(void *, long, long);
typedef long (*f_hlpp)(void *, long, long *, long *);
typedef long (*f_imginfo)(void *, FXImageInformation *);
typedef long (*f_readimg)(void *, unsigned char *, unsigned long);
typedef long (*f_prop)(void *, long, long, ...);

static f_init p_init; static f_void p_exit; static f_detect p_detect; static f_open p_open;
static f_h p_close, p_delete; static f_err p_err; static f_devinfo p_devinfo;
static f_hl p_prio, p_media, p_setae, p_setiso, p_setf, p_setev;
static f_hpp p_capae, p_capiso, p_capev, p_getshut;
static f_hp p_getae, p_getiso, p_getf, p_getev;
static f_hppp p_capshut; static f_hll p_setshut; static f_hlpp p_capf, p_release;
static f_hpp p_capwb, p_capdr; static f_hp p_getwb, p_getdr; static f_hl p_setwb, p_setdr;
static f_readimg p_readprev; static f_hpp p_buffer; static f_hp p_getmedia;
static f_hp p_getprio;
typedef long (*f_capzoom)(void *, long *, long *, long *, long *);
static f_capzoom p_capzoom;
typedef long (*f_h)(void *);
static f_hpp p_capmeter, p_capdrive, p_capkelvin; static f_hp p_getmeter, p_getdrive, p_getkelvin;
static f_hl p_setmeter, p_setdrive, p_setkelvin; static f_h p_poweroff;
static f_imginfo p_imginfo; static f_readimg p_readimg; static f_prop p_set, p_get, p_cap;

/* The SDK's getters write further than their documented size: GetCustomName
   memset tens of kilobytes into a 256-byte buffer (found under Guard Malloc).
   Every getter that fills an array or struct is given this much room, then
   only what is documented is copied out. */
#define FX_ROOM 65536
#define FX_PAD(out, n, call) do { long *pad_ = calloc(FX_ROOM / sizeof(long), sizeof(long)); \
    if (!pad_) return -1; long r_ = (call); memcpy((out), pad_, (n) * sizeof(long)); free(pad_); return r_; } while (0)

#define NEED(var, type, name) do { var = (type)dlsym(lib, name); \
    if (!var) { snprintf(err, errlen, "symbol %s missing", name); dlclose(lib); lib = NULL; return -2; } } while (0)

int fx_load(const char *dir, char *err, int errlen) {
    if (lib) return 0;
    char path[2048];
    snprintf(path, sizeof path, "%s/XAPI.bundle/Contents/MacOS/XAPI", dir);
    lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) { snprintf(err, errlen, "%s", dlerror()); return -1; }
    NEED(p_init, f_init, "XSDK_Init");           NEED(p_exit, f_void, "XSDK_Exit");
    NEED(p_detect, f_detect, "XSDK_Detect");     NEED(p_open, f_open, "XSDK_OpenEx");
    NEED(p_close, f_h, "XSDK_Close");            NEED(p_err, f_err, "XSDK_GetErrorNumber");
    NEED(p_devinfo, f_devinfo, "XSDK_GetDeviceInfo");
    p_capzoom = (f_capzoom)dlsym(lib, "XSDK_CapLensZoomPos");
    p_capmeter = (f_hpp)dlsym(lib, "XSDK_CapMeteringMode"); p_getmeter = (f_hp)dlsym(lib, "XSDK_GetMeteringMode"); p_setmeter = (f_hl)dlsym(lib, "XSDK_SetMeteringMode");
    p_capdrive = (f_hpp)dlsym(lib, "XSDK_CapDriveMode"); p_getdrive = (f_hp)dlsym(lib, "XSDK_GetDriveMode"); p_setdrive = (f_hl)dlsym(lib, "XSDK_SetDriveMode");
    p_capkelvin = (f_hpp)dlsym(lib, "XSDK_CapWBColorTemp"); p_getkelvin = (f_hp)dlsym(lib, "XSDK_GetWBColorTemp"); p_setkelvin = (f_hl)dlsym(lib, "XSDK_SetWBColorTemp");
    p_poweroff = (f_h)dlsym(lib, "XSDK_PowerOFF");
    NEED(p_prio, f_hl, "XSDK_SetPriorityMode"); NEED(p_getprio, f_hp, "XSDK_GetPriorityMode");  NEED(p_media, f_hl, "XSDK_SetMediaRecord");
    NEED(p_capae, f_hpp, "XSDK_CapAEMode");      NEED(p_getae, f_hp, "XSDK_GetAEMode");      NEED(p_setae, f_hl, "XSDK_SetAEMode");
    NEED(p_capshut, f_hppp, "XSDK_CapShutterSpeed"); NEED(p_getshut, f_hpp, "XSDK_GetShutterSpeed"); NEED(p_setshut, f_hll, "XSDK_SetShutterSpeed");
    NEED(p_capiso, f_hpp, "XSDK_CapSensitivity"); NEED(p_getiso, f_hp, "XSDK_GetSensitivity"); NEED(p_setiso, f_hl, "XSDK_SetSensitivity");
    NEED(p_capf, f_hlpp, "XSDK_CapAperture");    NEED(p_getf, f_hp, "XSDK_GetAperture");    NEED(p_setf, f_hl, "XSDK_SetAperture");
    NEED(p_capev, f_hpp, "XSDK_CapExposureBias"); NEED(p_getev, f_hp, "XSDK_GetExposureBias"); NEED(p_setev, f_hl, "XSDK_SetExposureBias");
    NEED(p_capwb, f_hpp, "XSDK_CapWBMode");      NEED(p_getwb, f_hp, "XSDK_GetWBMode");      NEED(p_setwb, f_hl, "XSDK_SetWBMode");
    NEED(p_capdr, f_hpp, "XSDK_CapDynamicRange"); NEED(p_getdr, f_hp, "XSDK_GetDynamicRange"); NEED(p_setdr, f_hl, "XSDK_SetDynamicRange");
    NEED(p_release, f_hlpp, "XSDK_ReleaseEx");
    NEED(p_imginfo, f_imginfo, "XSDK_ReadImageInfo"); NEED(p_readimg, f_readimg, "XSDK_ReadImage");
    NEED(p_delete, f_h, "XSDK_DeleteImage");
    NEED(p_readprev, f_readimg, "XSDK_ReadPreview");
    NEED(p_buffer, f_hpp, "XSDK_GetBufferCapacity");
    NEED(p_getmedia, f_hp, "XSDK_GetMediaRecord");
    NEED(p_set, f_prop, "XSDK_SetProp"); NEED(p_get, f_prop, "XSDK_GetProp"); NEED(p_cap, f_prop, "XSDK_CapProp");
    return 0;
}

int fx_is_loaded(void) { return lib != NULL; }

long fx_init(void) { return p_init(NULL); }
long fx_exit(void) { return p_exit(); }
long fx_detect(long kind, const char *ip, long *count) {
    char ipbuf[64] = {0}, name[64] = {0};
    if (ip) strncpy(ipbuf, ip, sizeof ipbuf - 1);
    return p_detect(kind, ipbuf, name, count);
}
long fx_open_ex(const char *device, void **h, long *mode) {
    char dev[64] = {0};
    strncpy(dev, device, sizeof dev - 1);
    return p_open(dev, h, mode, NULL);
}
long fx_close(void *h) { return p_close(h); }
long fx_get_error(void *h, long *api, long *e) { return p_err(h, api, e); }
long fx_get_device_info(void *h, FXDeviceInformation *i) {
    FXDeviceInformation *pad = calloc(1, FX_ROOM > sizeof *pad ? FX_ROOM : sizeof *pad);
    if (!pad) return -1;
    long r = p_devinfo(h, pad);
    memcpy(i, pad, sizeof *i);
    free(pad);
    return r;
}
long fx_set_priority_mode(void *h, long m) { return p_prio(h, m); }
long fx_get_priority_mode(void *h, long *m) { return p_getprio(h, m); }
long fx_set_media_record(void *h, long m) { return p_media(h, m); }
long fx_cap_ae_mode(void *h, long *n, long *l) { return p_capae(h, n, l); }
long fx_get_ae_mode(void *h, long *v) { return p_getae(h, v); }
long fx_set_ae_mode(void *h, long v) { return p_setae(h, v); }
long fx_cap_shutter(void *h, long *n, long *l, long *b) { return p_capshut(h, n, l, b); }
long fx_get_shutter(void *h, long *v, long *b) { return p_getshut(h, v, b); }
long fx_set_shutter(void *h, long v, long b) { return p_setshut(h, v, b); }
long fx_cap_sensitivity(void *h, long *n, long *l) { return p_capiso(h, n, l); }
long fx_get_sensitivity(void *h, long *v) { return p_getiso(h, v); }
long fx_set_sensitivity(void *h, long v) { return p_setiso(h, v); }
long fx_cap_zoom_pos(void *h, long *n, long *p) {
    if (!p_capzoom) return -1;
    return p_capzoom(h, n, p, NULL, NULL);
}
long fx_cap_aperture(void *h, long z, long *n, long *l) { return p_capf(h, z, n, l); }
long fx_get_aperture(void *h, long *v) { return p_getf(h, v); }
long fx_set_aperture(void *h, long v) { return p_setf(h, v); }
long fx_cap_exposure_bias(void *h, long *n, long *l) { return p_capev(h, n, l); }
long fx_get_exposure_bias(void *h, long *v) { return p_getev(h, v); }
long fx_set_exposure_bias(void *h, long v) { return p_setev(h, v); }
long fx_cap_wb(void *h, long *n, long *l) { return p_capwb(h, n, l); }
long fx_get_wb(void *h, long *v) { return p_getwb(h, v); }
long fx_set_wb(void *h, long v) { return p_setwb(h, v); }
long fx_cap_dynamic_range(void *h, long *n, long *l) { return p_capdr(h, n, l); }
long fx_get_dynamic_range(void *h, long *v) { return p_getdr(h, v); }
long fx_set_dynamic_range(void *h, long v) { return p_setdr(h, v); }
long fx_set_focus_area(void *h, long direction, long x, long y, long size) {
    long area[3] = { x, y, size };   // SDK_FocusArea, pack(1): three longs
    return p_set(h, 0x2205L, 2L, direction, area);
}
long fx_release_ex(void *h, long m, long *s, long *a) { return p_release(h, m, s, a); }
long fx_read_image_info(void *h, FXImageInformation *i) { return p_imginfo(h, i); }
long fx_read_image(void *h, uint8_t *d, unsigned long n) { return p_readimg(h, d, n); }
long fx_delete_image(void *h) { return p_delete(h); }
long fx_read_preview(void *h, uint8_t *d, unsigned long n) { return p_readprev(h, d, n); }
long fx_get_buffer_capacity(void *h, long *a, long *b) { return p_buffer(h, a, b); }
long fx_get_media_record(void *h, long *m) { return p_getmedia(h, m); }
long fx_get_battery(void *h, long o[8]) {
    return p_get(h, 0x4055L, 8L, &o[0], &o[1], &o[2], &o[3], &o[4], &o[5], &o[6], &o[7]);
}
long fx_get_media_capacity(void *h, long slot, long *blank, long *sectors, long *size, long *card) {
    return p_get(h, 0x4068L, 5L, slot, blank, sectors, size, card);
}
long fx_cap_prop3(void *h, long code, long a, long *n, long *l) { return p_cap(h, code, 3L, a, n, l); }
long fx_set_prop2(void *h, long code, long a, long v) { return p_set(h, code, 2L, a, v); }
long fx_get_prop2(void *h, long code, long a, long *v) { return p_get(h, code, 2L, a, v); }
long fx_get_focus_cap(void *h, FXFocusPosCap *c) {
    long size = (long)sizeof(FXFocusPosCap);
    c->lSize = size;
    c->lStructVer = 0x00010000L;
    return p_cap(h, 0x2259L, 2L, &size, c);
}
long fx_get_focus_indicator(void *h, long out[6]) { FX_PAD(out, 6, p_get(h, 0x226BL, 1L, pad_)); }
long fx_get_focus_area(void *h, long direction, long out[3]) { FX_PAD(out, 3, p_get(h, 0x2206L, 2L, direction, pad_)); }
long fx_get_face_frames(void *h, long *n, FXFaceFrame *f) {
    /* The caller holds 64 frames; the camera decides how many it writes. */
    FXFaceFrame *pad = calloc(1, FX_ROOM > 256 * sizeof(FXFaceFrame) ? FX_ROOM : 256 * sizeof(FXFaceFrame));
    if (!pad) return -1;
    long r = p_get(h, 0x2166L, 2L, n, pad);
    long k = *n < 0 ? 0 : (*n > 64 ? 64 : *n);
    memcpy(f, pad, (size_t)k * sizeof(FXFaceFrame));
    free(pad);
    return r;
}
long fx_get_shutter_count(void *h, long *a, long *b, long *c) { return p_get(h, 0x4113L, 3L, a, b, c); }
long fx_set_date_time(void *h, long y, long mo, long d, long hh, long mi, long s) {
    return p_set(h, 0x4001L, 6L, y, mo, d, hh, mi, s);
}
long fx_set_artist(void *h, const char *t) { return p_set(h, 0x407DL, 1L, t); }
long fx_set_copyright(void *h, const char *a, const char *b) { return p_set(h, 0x4045L, 2L, a, b); }
long fx_set_filename_prefix(void *h, long w, const char *t) { return p_set(h, 0x4047L, 2L, w, t); }
long fx_cap_wb_tune(void *h, long m, long *a, long *b, long *c, long *d) { return p_cap(h, 0x2324L, 5L, m, a, b, c, d); }
long fx_get_wb_tune(void *h, long m, long *r, long *b) { return p_get(h, 0x2305L, 3L, m, r, b); }
long fx_set_wb_tune(void *h, long m, long r, long b) { return p_set(h, 0x2304L, 3L, m, r, b); }
long fx_cap_mono(void *h, long *n1, long *l1, long *n2, long *l2) { return p_cap(h, 0x2196L, 4L, n1, n2, l1, l2); }
long fx_get_mono(void *h, long *w, long *g) { return p_get(h, 0x216BL, 2L, w, g); }
long fx_set_mono(void *h, long w, long g) { return p_set(h, 0x216AL, 2L, w, g); }
long fx_cap_metering(void *h, long *n, long *l) { return p_capmeter(h, n, l); }
long fx_get_metering(void *h, long *v) { return p_getmeter(h, v); }
long fx_set_metering(void *h, long v) { return p_setmeter(h, v); }
long fx_cap_drive(void *h, long *n, long *l) { return p_capdrive(h, n, l); }
long fx_get_drive(void *h, long *v) { return p_getdrive(h, v); }
long fx_set_drive(void *h, long v) { return p_setdrive(h, v); }
long fx_cap_kelvin(void *h, long *n, long *l) { return p_capkelvin(h, n, l); }
long fx_get_kelvin(void *h, long *v) { return p_getkelvin(h, v); }
long fx_set_kelvin(void *h, long v) { return p_setkelvin(h, v); }
long fx_set_comment(void *h, const char *t) { return p_set(h, 0x4043L, 1L, t); }
long fx_power_off(void *h) { return p_poweroff(h); }
long fx_set_prop0(void *h, long code) { return p_set(h, code, 0L); }
long fx_set_prop1(void *h, long code, long p1) { return p_set(h, code, 1L, p1); }
long fx_get_prop1(void *h, long code, long *p1) { return p_get(h, code, 1L, p1); }
long fx_cap_prop2(void *h, long code, long *n, long *l) { return p_cap(h, code, 2L, n, l); }

// Release modes, status, lens and backup: plain entry points, optional per model.
long fx_cap_release_ex(void *h, long *n, long *l) {
    static long (*f)(void *, long *, long *);
    if (!f) f = (long (*)(void *, long *, long *))dlsym(lib, "XSDK_CapReleaseEx");
    return f ? f(h, n, l) : -1;
}
long fx_release_status(void *h, long *v) {
    static long (*f)(void *, long *);
    if (!f) f = (long (*)(void *, long *))dlsym(lib, "XSDK_GetReleaseStatus");
    return f ? f(h, v) : -1;
}
#pragma pack(1)
typedef struct { char model[20]; char name[100]; char serial[20]; long is, mf, zoom; } fx_lens_raw;
#pragma pack()
long fx_lens_name(void *h, char *out, long size) {
    static long (*f)(void *, fx_lens_raw *);
    if (!f) f = (long (*)(void *, fx_lens_raw *))dlsym(lib, "XSDK_GetLensInfo");
    if (!f) return -1;
    fx_lens_raw *raw = calloc(1, FX_ROOM);
    if (!raw) return -1;
    long r = f(h, raw);
    if (r == 0) { strncpy(out, raw->name, size - 1); out[size - 1] = 0; }
    free(raw);
    return r;
}
long fx_firmware(void *h, char *out) {
    static long (*f)(void *, char *);
    if (!f) f = (long (*)(void *, char *))dlsym(lib, "XSDK_GetFirmwareVersion");
    if (!f) return -1;
    char *pad = calloc(1, FX_ROOM);
    if (!pad) return -1;
    long r = f(h, pad);
    strncpy(out, pad, 511); out[511] = 0;   /* the Swift side holds 512 */
    free(pad);
    return r;
}
long fx_backup_size(void *h, long *size) {
    static long (*f)(void *, long *, unsigned char *);
    if (!f) f = (long (*)(void *, long *, unsigned char *))dlsym(lib, "XSDK_GetBackupSettings");
    return f ? f(h, size, NULL) : -1;
}
long fx_backup_read(void *h, long *size, unsigned char *data) {
    static long (*f)(void *, long *, unsigned char *);
    if (!f) f = (long (*)(void *, long *, unsigned char *))dlsym(lib, "XSDK_GetBackupSettings");
    return f ? f(h, size, data) : -1;
}
long fx_backup_write(void *h, long size, unsigned char *data) {
    static long (*f)(void *, long, unsigned char *);
    if (!f) f = (long (*)(void *, long, unsigned char *))dlsym(lib, "XSDK_SetBackupSettings");
    return f ? f(h, size, data) : -1;
}
// GetFocusLimiterRange: pairs of absolute distances, in the camera's scale unit.
long fx_limiter_range(void *h, long *n, long *pairs) { return p_get(h, 0x226CL, 2L, n, pairs); }
long fx_cap_focus_area(void *h, long direction, long lo[3], long hi[3]) { return p_cap(h, 0x2235L, 3L, direction, lo, hi); }
long fx_force_shoot(void *h) {
    static long (*f)(void *, long);
    if (!f) f = (long (*)(void *, long))dlsym(lib, "XSDK_SetForceMode");
    return f ? f(h, 1L) : -1;    // XSDK_FORCESHOOTSTANDBY_SHOOT
}

// Camera mode, movie recording, and the movie exposure calls. Plain entry
// points, looked up when first used; -1 when this SDK build lacks one.
typedef long (*f_l)(void *, long);
typedef long (*f_pl)(void *, long *);
typedef long (*f_ppl)(void *, long *, long *);
typedef long (*f_ll)(void *, long long);
typedef long (*f_pll)(void *, long long *);
typedef long (*f_plpll)(void *, long *, long long *);
#define OPT(type, name) static type f; if (!f) f = (type)dlsym(lib, name); if (!f) return -1
long fx_get_mode(void *h, long *mode) { OPT(f_pl, "XSDK_GetMode"); return f(h, mode); }
long fx_set_mode(void *h, long mode) { OPT(f_l, "XSDK_SetMode"); return f(h, mode); }
long fx_cap_mode(void *h, long *n, long *l) { OPT(f_ppl, "XSDK_CapMode"); return f(h, n, l); }
long fx_rec_status(void *h, long *v) { OPT(f_pl, "XSDK_GetRecordingStatus"); return f(h, v); }
long fx_movie_get_l(const char *name, void *h, long *v) { long (*f)(void *, long *) = (long (*)(void *, long *))dlsym(lib, name); return f ? f(h, v) : -1; }
long fx_movie_set_l(const char *name, void *h, long v) { long (*f)(void *, long) = (long (*)(void *, long))dlsym(lib, name); return f ? f(h, v) : -1; }
long fx_movie_cap_l(const char *name, void *h, long *n, long *l) { long (*f)(void *, long *, long *) = (long (*)(void *, long *, long *))dlsym(lib, name); return f ? f(h, n, l) : -1; }
long fx_movie_get_shutter(void *h, long long *v) { OPT(f_pll, "XSDK_GetMovieShutterSpeed"); return f(h, v); }
long fx_movie_set_shutter(void *h, long long v) { OPT(f_ll, "XSDK_SetMovieShutterSpeed"); return f(h, v); }
long fx_movie_cap_shutter(void *h, long *n, long long *l) { OPT(f_plpll, "XSDK_CapMovieShutterSpeed"); return f(h, n, l); }
long fx_get_hms(void *h, long code, long *hh, long *mm, long *ss) { return p_get(h, code, 3L, hh, mm, ss); }
// GetCropAreaFrameInfo: x, y, horizontal and vertical length, colour, alpha.
long fx_crop_frame(void *h, long out[8]) { FX_PAD(out, 8, p_get(h, 0x2269L, 1L, pad_)); }

// Documented in the manual, plain or SetProp/GetProp shaped.
long fx_error_details(void *h, long *detail) { OPT(f_pl, "XSDK_GetErrorDetails"); return f(h, detail); }
long fx_focus_drive(void *h, long setting, long direction, long speed) { return p_set(h, 0x2275L, 3L, setting, direction, speed); }
long fx_limiter_end(void *h, long end, long mode) { return p_set(h, 0x226AL, 2L, end, mode); }
long fx_write_name(void *h, const char *name) {
    static long (*f)(void *, const char *);
    if (!f) f = (long (*)(void *, const char *))dlsym(lib, "XSDK_WriteDeviceName");
    return f ? f(h, name) : -1;
}
// SDK_FrameGuideGridInfo: lGridH[5], lGridV[5], widths H and V, colour index, alpha.
long fx_frame_grid(void *h, long direction, long info[14]) { return p_set(h, 0x4211L, 2L, direction, info); }
long fx_transparent_frame(void *h, long out[5]) { FX_PAD(out, 5, p_get(h, 0x424AL, 1L, pad_)); }
long fx_mic_level(void *h, long out[11]) { FX_PAD(out, 11, p_get(h, 0x3922L, 1L, pad_)); }
long fx_get_hmsf(void *h, long code, long *hh, long *mm, long *ss, long *ff) { return p_get(h, code, 4L, hh, mm, ss, ff); }

// Not in the manual or the public headers; shapes read from the SDK's own
// debug strings. Only for experiments from the command line.
long fx_changed_properties(void *h, void *list) {
    static long (*f)(void *, void *);
    if (!f) f = (long (*)(void *, void *))dlsym(lib, "XSDK_GetChangedProperty");
    return f ? f(h, list) : -1;
}
long fx_send_raw(void *h, unsigned char *data, unsigned long size) {
    static long (*f)(void *, unsigned char *, unsigned long);
    if (!f) f = (long (*)(void *, unsigned char *, unsigned long))dlsym(lib, "XSDK_SendRAWFromPC");
    return f ? f(h, data, size) : -1;
}
long fx_convert_raw(void *h, long quality) { OPT(f_l, "XSDK_ConvertRAWImage"); return f(h, quality); }

// AF ZONE CUSTOM: SDK_AFZoneCustomCapablity is mode + min (h, v) + max (h, v),
// five longs; SDK_AFZoneCustom is (h, v).
long fx_zone_custom_cap(void *h, long *num, long *out) { return p_cap(h, 0x2287L, 2L, num, out); }
long fx_zone_custom_get(void *h, long mode, long hv[2]) { FX_PAD(hv, 2, p_get(h, 0x2289L, 2L, mode, pad_)); }
long fx_zone_custom_set(void *h, long mode, long hh, long vv) {
    long hv[2] = { hh, vv };
    return p_set(h, 0x2288L, 2L, mode, hv);
}
// Clock.
long fx_get_datetime(void *h, long o[6]) { return p_get(h, 0x4002L, 6L, &o[0], &o[1], &o[2], &o[3], &o[4], &o[5]); }
long fx_get_time_diff(void *h, long *hh, long *mm) { return p_get(h, 0x4008L, 2L, hh, mm); }
long fx_set_time_diff(void *h, long hh, long mm) { return p_set(h, 0x4007L, 2L, hh, mm); }
// Custom AUTO POWER OFF ("2 MIN" slot): min and max.
long fx_custom_apo_range(void *h, long *lo, long *hi) { return p_cap(h, 0x4237L, 2L, lo, hi); }
long fx_time_diff_cap(void *h, long *nh, long *nm, long *hours, long *minutes) { return p_cap(h, 0x4012L, 4L, nh, nm, hours, minutes); }

// Any code of the model's table, read only: kind 1 GetProp, 2 CapProp. The
// arguments go as longs (pointers cast), as the variadic call wants on arm64.
long fx_prop_any(int kind, void *h, long code, long n, long *a) {
    f_prop f = kind == 2 ? p_cap : p_get;
    switch (n) {
    case 0: return f(h, code, 0L);
    case 1: return f(h, code, 1L, a[0]);
    case 2: return f(h, code, 2L, a[0], a[1]);
    case 3: return f(h, code, 3L, a[0], a[1], a[2]);
    case 4: return f(h, code, 4L, a[0], a[1], a[2], a[3]);
    case 5: return f(h, code, 5L, a[0], a[1], a[2], a[3], a[4]);
    case 6: return f(h, code, 6L, a[0], a[1], a[2], a[3], a[4], a[5]);
    default: return -1;
    }
}
// The camera's own PTP properties by code, outside the API table. Shapes from
// the SDK's trace strings: (hCamera, code, dataType, pValue) and
// (hCamera, code, pDataType, pValueType, pCount, pValues).
long fx_ptp_get(void *h, long code, long type, void *value) {
    static long (*f)(void *, long, long, void *);
    if (!f) f = (long (*)(void *, long, long, void *))dlsym(lib, "XSDK_GetPropertyValue");
    return f ? f(h, code, type, value) : -1;
}
long fx_ptp_caps(void *h, long code, long *type, long *valueType, long *count, void *values) {
    static long (*f)(void *, long, long *, long *, long *, void *);
    if (!f) f = (long (*)(void *, long, long *, long *, long *, void *))dlsym(lib, "XSDK_GetPropertyCaps");
    return f ? f(h, code, type, valueType, count, values) : -1;
}
// (hCamera, nPropertyCode, eDataType, pValue), from the SDK's trace string.
long fx_ptp_set(void *h, long code, long type, void *value) {
    static long (*f)(void *, long, long, void *);
    if (!f) f = (long (*)(void *, long, long, void *))dlsym(lib, "XSDK_SetPropertyValue");
    return f ? f(h, code, type, value) : -1;
}
// LOCK > FUNCTION SELECTION: three bitmaps (SDK manual 4.2.10.39-41).
long fx_lockcat_cap(void *h, long n[3], long *l1, long *l2, long *l3) { return p_cap(h, 0x4078L, 6L, &n[0], &n[1], &n[2], l1, l2, l3); }
long fx_lockcat_get(void *h, long out[3]) { return p_get(h, 0x4042L, 3L, &out[0], &out[1], &out[2]); }
long fx_lockcat_set(void *h, long a, long b, long c) { return p_set(h, 0x4041L, 3L, a, b, c); }
// In no header, shapes from the model's own table (Tools/sdk): custom bank
// names (Gls / Sls, 254 characters) and ISO AUTO 1 to 3 (Gl* / Sl*, SDK_ISOAuto
// packed: defaultISO, maxISO, minShutterSpeed, char name[32]).
long fx_custom_name_get(void *h, long slot, char *out) { return p_get(h, 0x2199L, 2L, slot, out); }
long fx_custom_name_set(void *h, long slot, const char *name) { return p_set(h, 0x2198L, 2L, slot, name); }
#pragma pack(push, 1)
typedef struct { long defaultISO, maxISO, minShutter; char name[32]; } fx_isoauto_t;
// The SDK may clear more than the struct before filling it (it did for custom
// names), so hand it a large zeroed buffer with the struct at the front.
typedef union { fx_isoauto_t s; char room[65536]; } fx_isoauto_room;
#pragma pack(pop)
long fx_isoauto_get(void *h, long n, long out[3]) {
    fx_isoauto_room *r = calloc(1, sizeof *r);
    if (!r) return -1;
    long rc = p_get(h, 0x2012L, 2L, n, &r->s);
    out[0] = r->s.defaultISO; out[1] = r->s.maxISO; out[2] = r->s.minShutter;
    free(r);
    return rc;
}
long fx_isoauto_set(void *h, long n, long base, long max, long minShutter) {
    fx_isoauto_room *r = calloc(1, sizeof *r);
    if (!r) return -1;
    if (p_get(h, 0x2012L, 2L, n, &r->s) != 0) memset(r, 0, sizeof *r);   // keeps the reserved name
    r->s.defaultISO = base; r->s.maxISO = max; r->s.minShutter = minShutter;
    long rc = p_set(h, 0x2011L, 2L, n, &r->s);
    free(r);
    return rc;
}

// SDK_FocusPosToDistance(int pulse, int zoomPos, int *num, int *den): exported by
// the model module (FF0021API) but in no API table; no camera handle. It runs
// internal command 0x4110 against the module's own pulse-to-distance table.
long fx_focus_distance(long pulse, long zoom, long *num, long *den) {
    static long (*f)(int, int, int *, int *);
    if (!f) {
        // The model bundle is loaded RTLD_LOCAL by XAPI: find it among the loaded
        // images and take its own handle, then look the symbol up there.
        for (uint32_t i = 0; i < _dyld_image_count() && !f; i++) {
            const char *name = _dyld_get_image_name(i);
            // macOS keeps it in Contents/MacOS, iOS flat in the bundle folder.
            if (!name || !strstr(name, "API.bundle/") || !strstr(name, "/FF00")) continue;
            void *h = dlopen(name, RTLD_NOW | RTLD_NOLOAD);
            if (h) f = (long (*)(int, int, int *, int *))dlsym(h, "SDK_FocusPosToDistance");
        }
    }
    if (!f) return -2;
    int n = 0, d = 0;
    long rc = f((int)pulse, (int)zoom, &n, &d);
    *num = n; *den = d;
    return rc;
}

// SDK_GetPhotometryLevel(hCamera, long meteringMode, long *level): exported by
// FF0021API, in no API table (no XSDK_ route). Its body runs internal command
// 0x2059 with the camera handle XAPI passes to every module call, so the
// app's own handle goes straight in. The level is the camera's metered
// exposure for that metering mode, what the M-mode indicator shows.
long fx_photometry_level(void *h, long mode, long *level) {
    static long (*f)(void *, long, long *);
    if (!f) {
        for (uint32_t i = 0; i < _dyld_image_count() && !f; i++) {
            const char *name = _dyld_get_image_name(i);
            if (!name || !strstr(name, "API.bundle/") || !strstr(name, "/FF00")) continue;
            void *m = dlopen(name, RTLD_NOW | RTLD_NOLOAD);
            if (m) f = (long (*)(void *, long, long *))dlsym(m, "SDK_GetPhotometryLevel");
        }
    }
    if (!f) return -2;
    *level = 0;
    return f(h, mode, level);
}

// Custom white balance measuring area (header only, no manual entry):
// (hCamera, lWBMode, SDK_CustomWBArea*) with {lX, lY, lSize, lMode}; lMode 1
// liveview, 2 playback. The SDK may clear more than the struct (it did for
// custom names), so it gets a large zeroed buffer with the struct at the front.
long fx_custom_wb_area_get(void *h, long wbMode, long out[4]) {
    long *b = calloc(1, 65536); if (!b) return -1;
    long rc = p_get(h, 0x2354L, 2L, wbMode, b);
    for (int i = 0; i < 4; i++) out[i] = b[i];
    free(b); return rc;
}
long fx_custom_wb_area_set(void *h, long wbMode, long x, long y, long size, long mode) {
    long *b = calloc(1, 65536); if (!b) return -1;
    b[0] = x; b[1] = y; b[2] = size; b[3] = mode;
    long rc = p_set(h, 0x2353L, 2L, wbMode, b);
    free(b); return rc;
}
// SELECT FOLDER (header only): GetFoldernameSuffix (lCategory, name, &number),
// SetFoldernameSuffix (lCategory, name, number), GetFoldernameList (&count,
// &current, lPriorityIndex, SDK_FOLDER_INFO[] packed: char[6], long, long, long).
long fx_folder_name_get(void *h, long category, char *name, long *number) {
    char *b = calloc(1, 65536); if (!b) return -1;
    long rc = p_get(h, 0x4075L, 3L, category, b, number);
    memcpy(name, b, 64); name[63] = 0;
    free(b); return rc;
}
long fx_folder_name_set(void *h, long category, const char *name, long number) {
    return p_set(h, 0x4074L, 3L, category, name, number);
}
long fx_folder_list(void *h, long *count, long *current, long priority, uint8_t *info, long infoSize) {
    uint8_t *b = calloc(1, 1 << 20); if (!b) return -1;
    long rc = p_get(h, 0x4076L, 4L, count, current, priority, b);
    memcpy(info, b, (size_t)(infoSize < (1 << 20) ? infoSize : (1 << 20)));
    free(b); return rc;
}

/* GetHistogramData 0x3555 (SDK manual p. 655; the struct in XAPIOpt_MOV.H).
   Read from FF0021API's Exec_GetHistogramData: it is GetDevicePropValue of
   PTP 0xD22F, and it is a two-step call.
     pData NULL: a 0x1000-byte buffer is read and *plSize = bytes / 16, the bins.
     pData set:  the buffer is *plSize * 16 bytes, so *plSize must already hold
                 the bin count, and pData is an array of *plSize entries of
                 { long lum, r, g, b } (pack 1, 32 bytes each on arm64); the wire
                 holds every luminance value first, then R, G and B.
   Calling it once with *plSize 0 and a buffer, as before, gave the transfer a
   zero-byte buffer: the session broke with COMMUNICATION on the camera. */
#pragma pack(push, 1)
typedef struct { long lum, r, g, b; } fx_histogram_bin;
#pragma pack(pop)
long fx_histogram(void *h, long *count, long *lum, long *r, long *g, long *b, long cap) {
    static long bins = 0;   /* learned once; the camera's count does not change */
    long rc = 0, size = 0;
    if (bins <= 0) {
        rc = p_get(h, 0x3555L, 2L, &size, NULL);
        if (rc != 0 || size <= 0 || size > 256) { *count = 0; return rc ? rc : -1; }
        bins = size;
    }
    fx_histogram_bin *d = calloc((size_t)bins, sizeof(fx_histogram_bin));
    if (!d) return -1;
    size = bins;
    rc = p_get(h, 0x3555L, 2L, &size, d);
    long n = size < 0 ? 0 : (size > cap ? cap : (size > bins ? bins : size));
    for (long i = 0; i < n; i++) { lum[i] = d[i].lum; r[i] = d[i].r; g[i] = d[i].g; b[i] = d[i].b; }
    *count = rc == 0 ? n : 0;
    free(d);
    return rc;
}
