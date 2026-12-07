# Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `No MeshCore companion found` | MeshCore board has BLE or Repeater firmware. Re-flash **Companion – USB Serial**. |
| `Need two USB serial devices; found 1` | charge-only cable, or Pi Zero without an OTG hub. `--list-ports` should show two devices. |
| Bridge restarts every 10 s | look at `journalctl -u meshbridge -n 50` for the first error. |
| Messages go one way only | check `direction` in `[[channels]]`; check both radios are on the channel slot you mapped. |
| Meshtastic → MeshCore works, reverse doesn't | MeshCore slot number wrong. In the MeshCore app, Public is slot 0, added channels follow. |
| Nothing from MeshCore | MeshCore radio preset must match the rest of your MeshCore mesh (`USA/Canada`). |
| Messages arrive twice | another bridge or a person re-posting; duplicates within 10 min are dropped automatically. |
| `Permission denied: /dev/ttyUSB0` (manual run) | `sudo usermod -aG dialout $USER`, log out and in. |
| Garbled names like `!a1b2c3d4` | the bridge hasn't heard that Meshtastic node's info yet; it fills in over time. |
| Pi Zero resets when a radio transmits | weak power supply; use 2.5 A and short cables. |
| Second radio misses messages | antennas too close together; separate them by 50 cm–1 m. |

## Bridge boards (setup F) and firmware

| Symptom | Likely cause / fix |
|---|---|
| Web flasher: no board in the list | Chrome or Edge on a computer only; use a data cable; hold BOOT while plugging in if the board has one. |
| App: "the bridge needs you next to it" | the button rule for firmware the bridge can't verify: switch it off and on (or hold its pair button 1 s), then Try again within 5 minutes. |
| App: "went back to version …" after an update | the new ESP32 firmware failed and rolled back; nothing is lost. |
| nRF52840 update stopped halfway | the board waits in update mode: tap **Send again**, or copy the `.uf2` by USB. |
| Phone won't pair with the bridge | pairing is open 2 minutes after a start; press the pair button or reset, then use the passkey from the USB console (or the web flasher's "Show my passkey"). After 3 failed tries a random passkey changes. |

More: [firmware-updates.md, section 7](firmware-updates.md#7-when-something-goes-wrong) and
[esp32-ble.md, section 12](esp32-ble.md#12-troubleshooting).

## Useful commands

```bash
systemctl status meshbridge
journalctl -u meshbridge -f                       # live log
sudo systemctl restart meshbridge
sudo systemctl stop meshbridge                    # free the ports to use the radio apps over USB
/opt/meshbridge/venv/bin/python /opt/meshbridge/bridge/meshbridge.py --list-ports
sudo -u meshbridge /opt/meshbridge/venv/bin/python /opt/meshbridge/bridge/meshbridge.py -v -c /etc/meshbridge/config.toml
```

Stop the service before connecting a radio to its phone/web app over USB; only one program
can use a serial port at a time.
