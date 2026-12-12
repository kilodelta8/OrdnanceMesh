# Windows notes

<!--
  @file SERIAL_NOTES.md
  @brief Windows serial/BLE permission notes for OrdnanceMesh.
  @author OrdnanceMesh Project
  @license Apache-2.0
-->

- **USB-Serial** needs no manifest entry on Windows: any user can open `COMx` once the driver is
  installed. T1000-E / RAK4631 / T-Deck enumerate via the built-in `usbser` driver; CP210x and CH340
  boards need the vendor driver (Silicon Labs / WCH) or they show up as unknown devices.
- Cheap CP2102 boards may share one serial number, so Windows can reassign a different `COM` number
  per port. Rescan on the Link tab instead of relying on a remembered number.
- **BLE** on Windows depends on the host stack; the BLE plugin has no Windows backend yet, so use
  USB-Serial or OrdnanceBox LAN.
- **Cleartext LAN** (`http://10.88.0.1:8081`) works without extra configuration. The first launch may
  trigger a Windows Defender Firewall prompt; allow it on *Private* networks.
