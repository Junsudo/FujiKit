// Runs the retagged macOS SDK inside an iOS app and says how far it gets.
const char *fx_probe(const char *dir);

// Drives ImageCaptureCore's ICDeviceBrowser directly on the main thread to see
// whether iOS enumerates the attached USB camera at all, apart from the Fuji SDK.
void ic_start(void);          // main thread, returns at once
const char *ic_report(void);  // main thread, after the run loop has had time

// Lists USB devices/interfaces in the IORegistry (vendor, product, class).
const char *io_probe(void);
