# Linux / Raspberry Pi notes

<!--
  @file README.md
  @brief Install notes for the Linux x86_64 and ARM64 (Pi 4/5) bundles.
  @author OrdnanceMesh Project
  @license Apache-2.0
-->

1. Runtime libs: `sudo apt install libgtk-3-0 libserialport0 libsqlite3-0`
2. Unpack the tarball to `/opt/ordnancemesh` and copy `ordnancemesh.desktop` to `~/.local/share/applications/`.
3. USB-Serial: install `99-ordnancemesh-serial.rules` (see header in that file) and join the `dialout` group.
4. BLE on desktop Linux: the BLE plugin has no Linux backend yet, so the Link tab will report
   Bluetooth unavailable. Use USB-Serial or the OrdnanceBox LAN link on Pi/Linux.
5. GPS: desktop Linux has no location plugin. The map still works; "Send PLI" reports a GPS error
   unless the app runs on a device with a location provider.
