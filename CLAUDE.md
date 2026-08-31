# FujiKit

Swift package and CLI for talking to a Fujifilm GFX100RF: PTP over USB through
ImageCaptureCore, and Fuji's own protocol over Wi-Fi.

## Layout

| File | Holds |
|---|---|
| `FujiPTPClient` / `FujiPTPSettings` | USB PTP, property get/set with the right sign |
| `FujiSDKPropertyTypes` | Which properties are INT16. Sign is not derivable from the code, so this table is the only source of truth |
| `FujiXAppSession` | Fuji's PTP/IP over TCP: the 82-byte init packet, then USB-style containers. Pins the socket to an interface |
| `FujiWirelessTether` | Settings and slot access over that session |
| `FujiTetherDiscovery` | The wireless tethering handshake, where the camera dials in rather than listening |
| `fuji-cli` | Commands for everything above |

## Things that cost time to find

| Item | Value |
|---|---|
| Camera SoftAP | `192.168.0.1`, ports 55740 command, 55741 event, 55742 liveview — not the ISO 15740 |
| Wireless tethering | Different shape entirely: the computer listens on TCP `51560` and broadcasts to the subnet on UDP `51562`; the camera then connects in |
| libfuji's broadcast address | Hardcoded to `192.168.1.255`, which reaches nothing on another subnet. Derived from the interface here |
| Subnet collision | The camera's network is `192.168.0.x`, and so is a typical house LAN. With both up the routing table sends the camera's address to the router. `IP_BOUND_IF` pins the socket instead — pulling the ethernet cable also works |
| Transaction id | Fuji wants the first one (OpenSession) numbered 1, not 0 |
| `0xD043` | INT16 while every other property in the flash block is UINT16. This is why sign has to be a table and cannot be a rule |

## CLI

Commands starting `usb-` and `wifi-tether` skip the Bluetooth scan; everything
else pairs over BLE first. A new command that does not need Bluetooth has to be
dispatched before that scan or it will hang waiting for a camera that is not
advertising.

Reference for the protocol itself: <https://github.com/Junsudo/fuji-ptp-notes>
