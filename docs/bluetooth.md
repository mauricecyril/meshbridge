# Bluetooth (BLE) connections for the Pi / Linux bridge

The Pi/Linux bridge can talk to either radio, or both, over **Bluetooth LE** instead of USB.
No cables between the bridge and the radios: put the radios where reception is best (a window,
a mast) within Bluetooth range of the Pi.

```mermaid
flowchart LR
    subgraph Pi["Raspberry Pi / Linux PC"]
        b["meshbridge"]
    end
    mc["MeshCore radio<br/>BLE Companion firmware"] <-.->|Bluetooth LE| b
    b <-.->|Bluetooth LE| mt["Meshtastic radio<br/>Bluetooth on"]
```

You can also **mix**: for example MeshCore over Bluetooth and Meshtastic on USB.

```mermaid
flowchart LR
    mc["MeshCore radio (BLE)"] <-.->|Bluetooth| b["meshbridge"]
    b <-->|USB| mt["Meshtastic radio"]
```

Everything else is the same as with USB: the same relay rules (no DMs, only your channel
pairs), health checks, and automatic restarts.

## When to use it

| | USB | Bluetooth |
|---|---|---|
| Cables | yes | none |
| Distance bridge ↔ radio | cable length | about 5–10 m indoors |
| Reliability | best | good; reconnects automatically after drop-outs |
| Radio firmware (MeshCore) | Companion – USB Serial | Companion – **BLE** |
| Meshtastic | any | Bluetooth must be enabled |
| Works in Docker | yes | not supported (use the native install) |

**One rule:** a radio can only have one Bluetooth connection at a time. Disconnect your phone
from a radio before the bridge uses it (and stop the bridge before you connect your phone).

## What you need

- A Pi with built-in Bluetooth (Zero 2 W, 3, 4, 5) or a Linux PC with a Bluetooth adapter.
- MeshCore radio flashed with **Companion – BLE** firmware (not USB Serial).
- Meshtastic radio with Bluetooth enabled (default on most boards).

## Step 1: install with Bluetooth support

```bash
sudo ./install.sh --with-ble
```

This installs BlueZ, turns Bluetooth on (including DietPi, where it's off by default), and lets
the `meshbridge` user use it. For the Pi image, build it with `--ble` (see the end of this page).

## Step 2: find your radios

```bash
sudo systemctl stop meshbridge
/opt/meshbridge/venv/bin/python /opt/meshbridge/bridge/meshbridge.py --scan-ble
```

Example output:

```
Scanning for 10 s… (radios must have Bluetooth on and not be connected to a phone)
  [meshcore]  ble_address = "D4:8A:FC:11:22:33"   # MeshCore-Bridge, signal -61 dBm
  [meshtastic]  ble_address = "E8:31:CD:44:55:66"   # Bridge_5566, signal -58 dBm
```

## Step 3: pair each radio once

Both radios ask for a PIN the first time. The PIN is shown on the radio's screen, or set in the
radio's app (Meshtastic: *Bluetooth → Pairing mode*; MeshCore: the companion's BLE PIN setting).

```bash
sudo bluetoothctl
[bluetooth]# scan on
[bluetooth]# pair E8:31:CD:44:55:66      # enter the PIN when asked
[bluetooth]# trust E8:31:CD:44:55:66
[bluetooth]# pair D4:8A:FC:11:22:33
[bluetooth]# trust D4:8A:FC:11:22:33
[bluetooth]# scan off
[bluetooth]# quit
```

`trust` lets the bridge reconnect by itself after a reboot or drop-out. For MeshCore you can
instead put the PIN in the config (`ble_pin`), and the bridge pairs on first connect.

## Step 4: configure

Edit `/etc/meshbridge/config.toml`:

**Both radios over Bluetooth**

```toml
[meshcore]
transport = "ble"
ble_address = "D4:8A:FC:11:22:33"
# ble_pin = "123456"          # optional: the MeshCore companion's PIN

[meshtastic]
transport = "ble"
ble_address = "E8:31:CD:44:55:66"   # or the radio's Bluetooth name, e.g. "Bridge_5566"

[[channels]]
meshcore = 0
meshtastic = 0
direction = "both"
```

**Mixed: MeshCore over Bluetooth, Meshtastic on USB**

```toml
[meshcore]
transport = "ble"
ble_address = "D4:8A:FC:11:22:33"

[meshtastic]
transport = "serial"
port = "auto"          # the only USB radio is taken as Meshtastic

[[channels]]
meshcore = 0
meshtastic = 0
direction = "both"
```

Then start it and watch the log:

```bash
sudo systemctl start meshbridge
journalctl -u meshbridge -f
```

```
INFO meshbridge: MeshCore connected on BLE D4:8A:FC:11:22:33 as 'Bridge'
INFO meshbridge: Meshtastic connected on BLE E8:31:CD:44:55:66 as 'Bridge' (!cd445566)
INFO meshbridge: Bridge running. Channel map: [...]
```

`--list-channels` works over Bluetooth too.

## Pi image with Bluetooth

```bash
./tools/build-image.sh --board rpi234 --wifi-ssid "MyWiFi" --ble --config my-ble-config.toml
```

`--ble` turns Bluetooth on during first boot (it's automatic if your config uses
`transport = "ble"`). Pair the radios over SSH after first boot (Step 3), then
`sudo systemctl restart meshbridge`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `--scan-ble` finds nothing | Bluetooth off on the radio, or a phone is connected to it; on DietPi run `dietpi-config` → Advanced Options → Bluetooth ON. |
| `No MeshCore companion answered on BLE …` | MeshCore has USB Serial firmware; flash **Companion – BLE**. Or pairing failed: pair again with `bluetoothctl`. |
| Connects, then drops every few minutes | Radio too far or behind metal; move it closer. Weak Pi power supplies also cause Bluetooth drop-outs. |
| Works when run by hand, not as a service | Re-run `sudo ./install.sh --with-ble` so the `meshbridge` user is in the `bluetooth` group. |

## Security notes

- Pairing with a PIN encrypts the Bluetooth link. Use a non-default PIN on both radios.
- `ble_pin` in the config file is readable only by root and the `meshbridge` service.
- The service sandbox stays closed to the network; Bluetooth goes through the system's BlueZ
  service over a local socket.
