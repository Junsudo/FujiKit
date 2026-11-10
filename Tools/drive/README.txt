One run for a camera session: Tools/drive/run-all.sh
  USB cable, CONNECTION MODE USB TETHER SHOOTING AUTO, STILL switch, a card with room.
  About 12 minutes, plus three hand steps it asks for (aspect dial to C and back,
  one cable pull). --no-hands skips those. Results in ~/FujiTest/<date-time>;
  read summary.txt there.

Order, least to most invasive:
  00  fuji-cli snapshot of every still setting  -> before.json
  06  fuji-cli: busy bits, clock, zone custom, power-off slot, limiter ends
  01  app: liveview rate (liveview.log)          02  app: focus slider, loupe
  07  app: hold-to-drive, AF range ends, clock sync, grid on camera, busy banner
  03  app: astro on/off                           04  app: two 5 s bulb frames + dark, in MF
  05  fuji-cli: DRIVE MODE to Movie and back (SetMode is unsupported on this body)
  08  fuji-cli, hands: aspect dial reads          09  app, hands: reconnect after a cable pull
  99  fuji-cli: SetForceMode, restore before.json, snapshot after.json, camera priority

Put back on exit, even on Ctrl-C: the camera settings in before.json and the
app's whole preference domain. Shots go to the run folder. Not put back: the
grid the app draws on the camera's screen, the AF range end positions, and the
camera clock (set to the Mac on purpose).

A single script by hand:
  app:      FUJI_TETHER_DRIVE=$PWD/Tools/drive/01-liveview.txt ~/Applications/FujiUSB.app/Contents/MacOS/FujiUSB
  fuji-cli: .build/debug/fuji-cli xsdk-probe --usb --script Tools/drive/06-sdk-experiments.txt

Reading what the SDK does not document (fuji-cli, reads only):
  10-undocumented-read.txt  every G/C code in Tools/sdk/gfx100rf_api_codes.tsv, then every PTP property
  11-meter-hunt.txt         which PTP properties change while the light changes
Tools/sdk/api_table.c dumps the model's own code table without a camera:
  clang -o /tmp/t Tools/sdk/api_table.c && /tmp/t Vendor/FujiXSDK/macOS/FF0021API.bundle/Contents/MacOS/FF0021API
