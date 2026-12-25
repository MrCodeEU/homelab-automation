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

Each repeater connects to the FRITZ!Box itself, not to another repeater,
over Wi-Fi: the old house has no LAN cabling. Powerline gave about the same
speed but became unstable under appliance load (dishwasher, washing machine,
induction hob, heat pump). The only wired option would be MoCA over the
satellite coax (European band), which could join the two repeaters but not
the FRITZ!Box. nas cannot move to the switch side (no space). The Wi-Fi
clients (phones, laptops, TV) share the same radios as the backhaul.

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

## Incidents

- 2026-12-25 01:14-01:20: a repeater (backhaul MAC `96:76:C3:03:2C:80`)
  lost the FRITZ!Box and failed to log in again for about 5 minutes. A
  repeater had narrowed its 2.4 GHz channel bandwidth at 01:14:44, and the
  Box renewed its internet connection at 01:16:07. All three home Ziti
  routers missed controller heartbeats from 01:14:44, every Ziti vhost
  returned 502, and nuc's DNS lookups timed out from 01:14:34. The same
  repeater also failed to log in on 2026-12-24 from 02:08, which matches
  that night's Ziti error spike, earlier blamed on the Nuclei scan.

  The MAC is the FRITZ!Box's own 5 GHz network (the mesh backhaul), so all
  three repeaters lost the Box at once; it also happened on 2026-12-22
  01:40-01:44. The Box picked its 5 GHz channel automatically. Fix on
  2026-12-25 13:30: 5 GHz fixed to channel 40 (non-DFS), 2.4 and 6 GHz stay
  on Autokanal. If drops recur, check whether the 5 GHz width (160 MHz on
  channel 40 spans 36-64, partly DFS) still lets a radar event force a change.
