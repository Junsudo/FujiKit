// Thin C bridge to the FUJIFILM X/GFX Camera Control SDK (XAPI), opened with
// dlopen from Vendor/FujiXSDK/macOS (or the copy inside the app). The SDK's
// headers are kept for reference in Vendor/FujiXSDK/HEADERS; only the
// prototypes and the two pack(1) structures used here are declared below,
// which keeps the Windows-only parts of XAPI.H out of the build. The SDK's own
// Get/Set/CapProp entry points are C variadic
// functions; on Apple arm64 variadic arguments travel on the stack, so they
// must be called from C with the right prototype — never through a Swift or
// ctypes cast of the function pointer. Every fx_* call below is fixed-arity.
#ifndef CFUJIXSDK_H
#define CFUJIXSDK_H

#include <stdint.h>

#pragma pack(push, 1)
/// XSDK_ImageInformation (88 bytes).
typedef struct {
    char  strInternalName[32];
    long  lFormat;
    long  lDataSize;
    long  lImagePixHeight;
    long  lImagePixWidth;
    long  lImageBitDepth;
    long  lPreviewSize;
    void *hImage;
} FXImageInformation;

/// XSDK_DeviceInformation (1857 bytes).
typedef struct {
    char    strVendor[256];
    char    strManufacturer[256];
    char    strProduct[256];
    char    strFirmware[256];
    char    strDeviceType[256];
    char    strSerialNo[256];
    char    strFramework[256];
    uint8_t bDeviceId;
    char    strDeviceName[32];
    char    strYNo[32];
} FXDeviceInformation;
#pragma pack(pop)

/// Opens <dir>/XAPI.bundle/Contents/MacOS/XAPI and resolves every entry point.
/// Returns 0 on success; on failure writes a reason into err.
int fx_load(const char *dir, char *err, int errlen);
int fx_is_loaded(void);

long fx_init(void);
long fx_exit(void);
long fx_detect(long interfaceKind, const char *ipAddress, long *count);
long fx_open_ex(const char *device, void **handle, long *cameraMode);
long fx_close(void *handle);
long fx_get_error(void *handle, long *apiCode, long *errCode);
long fx_get_device_info(void *handle, FXDeviceInformation *info);

long fx_set_priority_mode(void *handle, long mode);
long fx_get_priority_mode(void *handle, long *mode);
long fx_set_media_record(void *handle, long mode);

long fx_cap_ae_mode(void *handle, long *num, long *list);
long fx_get_ae_mode(void *handle, long *value);
long fx_set_ae_mode(void *handle, long value);

long fx_cap_shutter(void *handle, long *num, long *list, long *bulbCapable);
long fx_get_shutter(void *handle, long *value, long *bulb);
long fx_set_shutter(void *handle, long value, long bulb);

long fx_cap_sensitivity(void *handle, long *num, long *list);
long fx_get_sensitivity(void *handle, long *value);
long fx_set_sensitivity(void *handle, long value);

long fx_cap_aperture(void *handle, long zoomPos, long *num, long *list);
long fx_cap_zoom_pos(void *handle, long *num, long *positions);
long fx_get_aperture(void *handle, long *value);
long fx_set_aperture(void *handle, long value);

long fx_cap_exposure_bias(void *handle, long *num, long *list);
long fx_get_exposure_bias(void *handle, long *value);
long fx_set_exposure_bias(void *handle, long value);

long fx_cap_wb(void *handle, long *num, long *list);
long fx_get_wb(void *handle, long *value);
long fx_set_wb(void *handle, long value);

long fx_cap_dynamic_range(void *handle, long *num, long *list);
long fx_get_dynamic_range(void *handle, long *value);
long fx_set_dynamic_range(void *handle, long value);

/// XSDK_SetProp(h, 0x2205, 2, direction, &SDK_FocusArea{h, v, size}).
long fx_set_focus_area(void *handle, long direction, long h, long v, long size);

long fx_release_ex(void *handle, long mode, long *shotOption, long *afStatus);
long fx_read_image_info(void *handle, FXImageInformation *info);
long fx_read_image(void *handle, uint8_t *data, unsigned long size);
/// Low-resolution JPEG of the image at the top of the queue; the image stays
/// in the queue. Available when lPreviewSize is non-zero.
long fx_read_preview(void *handle, uint8_t *data, unsigned long size);
long fx_get_buffer_capacity(void *handle, long *shootFrames, long *totalFrames);
long fx_get_media_record(void *handle, long *mode);
/// XSDK_GetProp(h, 0x4055, 8, ...): body, body 2, grip, grip 2 level, then the
/// same four as 0-100 ratios.
long fx_get_battery(void *handle, long out[8]);
/// XSDK_GetProp(h, 0x4068, 5, slot, &blankFrames, &sectors, &sectorSize, &cardSize).
long fx_get_media_capacity(void *handle, long slot, long *blankFrames, long *sectors, long *sectorSize, long *cardSize);
long fx_delete_image(void *handle);

/// XSDK_SetProp(h, code, 0) / (h, code, 1, p1); XSDK_GetProp(h, code, 1, &p1);
/// XSDK_CapProp(h, code, 2, &num, list).
/// SDK_FOCUS_POS_CAP: eight longs.
typedef struct {
    long lSize, lStructVer, lPlsINF, lPlsMOD, lOverINF, lOverMOD, lDepthCap, lMinStep;
} FXFocusPosCap;

/// SDK_FaceFrameInfo. Positions and lengths are in percent, 100% = 1024.
typedef struct {
    long lID, lTime, lX, lY, lLength_H, lLength_V, lColorR, lColorG, lColorB,
         lAlpha, lType, lLikeness, lDisp, lSelected;
} FXFaceFrame;

long fx_cap_prop3(void *handle, long apiCode, long first, long *num, long *list);
long fx_set_prop2(void *handle, long apiCode, long first, long value);
long fx_get_prop2(void *handle, long apiCode, long first, long *value);
long fx_get_focus_cap(void *handle, FXFocusPosCap *cap);
/// SDK_FOCUS_LIMITER_INDICATOR: current, DOF near, DOF far, A, B, status.
long fx_get_focus_indicator(void *handle, long out[6]);
long fx_get_focus_area(void *handle, long direction, long out[3]);
long fx_get_face_frames(void *handle, long *num, FXFaceFrame *frames);
long fx_get_shutter_count(void *handle, long *front, long *total, long *exchange);
long fx_set_date_time(void *handle, long year, long month, long day, long hour, long minute, long second);
long fx_set_artist(void *handle, const char *text);
long fx_set_copyright(void *handle, const char *first, const char *second);
long fx_set_filename_prefix(void *handle, long which, const char *text);
long fx_cap_wb_tune(void *handle, long mode, long *rMin, long *bMin, long *rMax, long *bMax);
long fx_get_wb_tune(void *handle, long mode, long *r, long *b);
long fx_set_wb_tune(void *handle, long mode, long r, long b);
long fx_cap_mono(void *handle, long *warmCoolCount, long *warmCool, long *redGreenCount, long *redGreen);
long fx_get_mono(void *handle, long *warmCool, long *redGreen);
long fx_set_mono(void *handle, long warmCool, long redGreen);
long fx_cap_metering(void *handle, long *num, long *list);
long fx_get_metering(void *handle, long *value);
long fx_set_metering(void *handle, long value);
long fx_cap_drive(void *handle, long *num, long *list);
long fx_get_drive(void *handle, long *value);
long fx_set_drive(void *handle, long value);
long fx_cap_kelvin(void *handle, long *num, long *list);
long fx_get_kelvin(void *handle, long *value);
long fx_set_kelvin(void *handle, long value);
long fx_set_comment(void *handle, const char *text);
long fx_power_off(void *handle);
long fx_error_details(void *handle, long *detail);
long fx_focus_drive(void *handle, long setting, long direction, long speed);
long fx_limiter_end(void *handle, long end, long mode);
long fx_write_name(void *handle, const char *name);
long fx_frame_grid(void *handle, long direction, long info[14]);
long fx_transparent_frame(void *handle, long out[5]);
long fx_mic_level(void *handle, long out[11]);
long fx_get_hmsf(void *handle, long code, long *hours, long *minutes, long *seconds, long *frames);
long fx_changed_properties(void *handle, void *list);
long fx_send_raw(void *handle, unsigned char *data, unsigned long size);
long fx_convert_raw(void *handle, long quality);
long fx_crop_frame(void *handle, long out[8]);
long fx_get_mode(void *handle, long *mode);
long fx_set_mode(void *handle, long mode);
long fx_cap_mode(void *handle, long *count, long *modes);
long fx_rec_status(void *handle, long *status);
long fx_movie_get_l(const char *name, void *handle, long *value);
long fx_movie_set_l(const char *name, void *handle, long value);
long fx_movie_cap_l(const char *name, void *handle, long *count, long *values);
long fx_movie_get_shutter(void *handle, long long *value);
long fx_movie_set_shutter(void *handle, long long value);
long fx_movie_cap_shutter(void *handle, long *count, long long *values);
long fx_get_hms(void *handle, long code, long *hours, long *minutes, long *seconds);
long fx_force_shoot(void *handle);
long fx_cap_focus_area(void *handle, long direction, long lo[3], long hi[3]);
long fx_cap_release_ex(void *handle, long *count, long *modes);
long fx_release_status(void *handle, long *status);
long fx_lens_name(void *handle, char *out, long size);
long fx_firmware(void *handle, char *out);
long fx_backup_size(void *handle, long *size);
long fx_backup_read(void *handle, long *size, unsigned char *data);
long fx_backup_write(void *handle, long size, unsigned char *data);
long fx_limiter_range(void *handle, long *count, long *pairs);
long fx_set_prop0(void *handle, long apiCode);
long fx_set_prop1(void *handle, long apiCode, long p1);
long fx_get_prop1(void *handle, long apiCode, long *p1);
long fx_cap_prop2(void *handle, long apiCode, long *num, long *list);

long fx_zone_custom_cap(void *handle, long *num, long *out);
long fx_zone_custom_get(void *handle, long mode, long hv[2]);
long fx_zone_custom_set(void *handle, long mode, long h, long v);
long fx_get_datetime(void *handle, long out[6]);
long fx_get_time_diff(void *handle, long *hour, long *minute);
long fx_set_time_diff(void *handle, long hour, long minute);
long fx_custom_apo_range(void *handle, long *lo, long *hi);
long fx_time_diff_cap(void *handle, long *nh, long *nm, long *hours, long *minutes);

long fx_prop_any(int kind, void *handle, long code, long n, long *args);
long fx_ptp_get(void *handle, long code, long type, void *value);
long fx_ptp_caps(void *handle, long code, long *type, long *valueType, long *count, void *values);
long fx_ptp_set(void *handle, long code, long type, void *value);
long fx_focus_distance(long pulse, long zoom, long *num, long *den);
long fx_custom_wb_area_get(void *handle, long wbMode, long out[4]);
long fx_photometry_level(void *h, long mode, long *level);
long fx_histogram(void *handle, long *count, long *lum, long *r, long *g, long *b, long cap);
long fx_custom_wb_area_set(void *handle, long wbMode, long x, long y, long size, long mode);
long fx_folder_name_get(void *handle, long category, char *name, long *number);
long fx_folder_name_set(void *handle, long category, const char *name, long number);
long fx_folder_list(void *handle, long *count, long *current, long priority, uint8_t *info, long infoSize);

long fx_lockcat_cap(void *handle, long n[3], long *l1, long *l2, long *l3);
long fx_lockcat_get(void *handle, long out[3]);
long fx_lockcat_set(void *handle, long a, long b, long c);

long fx_custom_name_get(void *handle, long slot, char *out);
long fx_custom_name_set(void *handle, long slot, const char *name);
long fx_isoauto_get(void *handle, long n, long out[3]);
long fx_isoauto_set(void *handle, long n, long base, long max, long minShutter);

#endif
