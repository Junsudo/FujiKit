// Runs the retagged macOS SDK inside an iOS app and says how far it gets.
const char *fx_probe(const char *dir);

// Drives ImageCaptureCore's ICDeviceBrowser directly on the main thread to see
// whether iOS enumerates the attached USB camera at all, apart from the Fuji SDK.
void ic_start(void);          // main thread, returns at once
const char *ic_report(void);  // main thread, after the run loop has had time
void ic_reset(void);           // clears ImageCaptureCore authorization, main thread
const char *ic_reset_result(void);
int ic_found(void);            // the delegate has seen a device

// Lists USB devices/interfaces in the IORegistry (vendor, product, class).
const char *io_probe(void);
int io_count(void);            // IOUSBHostDevice entries now, -1 if unreachable
int ic_count(void);            // devices ImageCaptureCore holds now, -1 before ic_start
const char *net_probe(const char *dir); // interfaces as iOS lists them and as the SDK's getNicInfo takes them
int nic_hook(int on);                   // show bridge* (Personal Hotspot) to the SDK as en99
void nic_alias(const char *src);     // "bridge" (default) or "lo0": what en99 copies
int detect_fast_hook(void);          // rebinds FTLPTPIP's send/time/gettimeofday; count of imports patched
void detect_fast(int on);            // around one Detect: end its wait once the camera is answered
int detect_fast_fired(void);         // the camera was answered during the last Detect
