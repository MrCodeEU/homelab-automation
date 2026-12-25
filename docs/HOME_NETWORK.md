# Home network

Physical layout of the home LAN (`192.168.50.0/24`), as described by the
owner on 2026-12-25. Use it to work out which traffic shares a link: the
Ziti overlay, the backups and the monitoring all run on top of it.

## Layout

```
fiber 300/300 Mbit/s
      |
     ONT
      |
FRITZ!Box 5690 Pro (192.168.50.1, middle of the house)
      |
      +-- mesh -- FRITZ!Repeater 3000 AX (living room)
      |             +-- nas         192.168.50.80   2.5G port
      |             +-- wd-mycloud  192.168.50.176  1G port
      |
      +-- mesh -- FRITZ!Repeater 6000 (owner's room, opposite side)
      |             +-- 2.5G switch
      |                   +-- ugreen         192.168.50.86  2.5G
      |                   +-- nuc            192.168.50.30  1G
      |                   +-- homeassistant  192.168.50.31
      |
      +-- mesh -- FRITZ!Repeater 1200 AX (another room, weak coverage)
```

Each repeater connects to the FRITZ!Box itself, not to another repeater.
The Wi-Fi clients (phones, laptops, TV) share the same mesh.

## What crosses the mesh

Traffic between two hosts on the same repeater stays local: nuc, ugreen and
Home Assistant talk through the 2.5G switch. Traffic between the two sides
of the house crosses two mesh hops (repeater -> FRITZ!Box -> repeater):

| Flow | Path | Notes |
|---|---|---|
| nas <-> ugreen, nas <-> nuc | 3000 AX -> Box -> 6000 | 99 Mbit/s measured nas -> ugreen (iperf3, 2026-11-04, `ZERO_TRUST_INVENTORY.md`) |
| nas backup -> ugreen (rclone SFTP over Ziti) | 3000 AX -> Box -> 6000 | nightly around 04:00-05:00 |
| nuc backup -> wd-mycloud (SMB, `wd-cloud` remote) | 6000 -> Box -> 3000 AX | ~83 Mbit/s around 03:30 |
| Ziti link nas router <-> nuc router | 3000 AX -> Box -> 6000 | every nas vhost goes this way or via mljr |
| nuc, ugreen, HA <-> internet (incl. Ziti control channel to mljr) | 6000 -> Box | speedtest-metrics on nuc fills it hourly for ~23 s |
| nas, wd-mycloud <-> internet (pCloud upload capped at 4 MiB/s) | 3000 AX -> Box | |

Local, no mesh hop: the nuc backup to ugreen (700+ Mbit/s around 03:30),
the iperf3 tests nuc <-> ugreen, nas <-> wd-mycloud.

## Measured

- Internet: about 300 down and 190-240 up (speedtest-metrics on nuc, December 2026).
- nas -> ugreen across the mesh: 99 Mbit/s (2026-11-04).
- nuc <-> ugreen on the switch: 700-940 Mbit/s (iperf3 over Ziti; nuc's 1G port is the limit).
