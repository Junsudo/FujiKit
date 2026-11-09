Scripts for `FUJI_TETHER_DRIVE=<file>` on FujiUSB with a camera plugged in.
Each writes `<file>.log` beside itself; screenshots land next to the script.
Run: `FUJI_TETHER_DRIVE=$PWD/Tools/drive/01-liveview.txt ~/Applications/FujiUSB.app/Contents/MacOS/FujiUSB`
Every script puts back what it changes. Shots go to the save folder, so point
`tether.folder` somewhere disposable first.
For the aspect dial, fuji-cli: `xsdk-probe --usb --script` with `cropframe`, `frame`
and `get imagesize` at each dial position, C included.
06-sdk-experiments.txt is for fuji-cli, not the app. `rawconv <file.RAF>` is
left out on purpose: run it by hand once the camera is in USB RAW CONV. mode.
