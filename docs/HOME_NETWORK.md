# Home network

Physical layout of the home LAN (`192.168.50.0/24`), as described by the
owner on 2026-12-25 and corrected on 2026-12-28 (the two big repeaters had
been swapped in a test weeks before). Use it to work out which traffic shares a link: the
Ziti overlay, the backups and the monitoring all run on top of it.

## Layout

```
fiber 300/300 Mbit/s
      |
     ONT
      |
FRITZ!Box 5690 Pro (192.168.50.1, middle of the house)
      |
      +-- mesh -- FRITZ!Repeater 6000 (living room)
      |             +-- nas         192.168.50.80
      |             +-- wd-mycloud  192.168.50.176
      |
      +-- mesh -- FRITZ!Repeater 3000 AX (owner's room, opposite side)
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
| nas <-> ugreen, nas <-> nuc | 6000 -> Box -> 3000 AX | about 200 from nas, 280 to nas (24 h study, see below) |
| nas backup -> ugreen (rclone SFTP over Ziti) | 6000 -> Box -> 3000 AX | nightly around 04:00-05:00 |
| nuc backup -> wd-mycloud (SMB, `wd-cloud` remote) | 3000 AX -> Box -> 6000 | ~83 Mbit/s around 03:30 |
| Ziti link nas router <-> nuc router | 6000 -> Box -> 3000 AX | every nas vhost goes this way or via mljr |
| nuc, ugreen, HA <-> internet (incl. Ziti control channel to mljr) | 3000 AX -> Box | speedtest-metrics on nuc fills it hourly for ~23 s |
| nas, wd-mycloud <-> internet (pCloud upload capped at 4 MiB/s) | 6000 -> Box | |

Local, no mesh hop: the nuc backup to ugreen (700+ Mbit/s around 03:30),
the iperf3 tests nuc <-> ugreen, nas <-> wd-mycloud.

## Measured

- Internet: about 300 down and 190-240 up (speedtest-metrics on nuc, December 2026).
- nas -> ugreen across the mesh: 99 Mbit/s (2026-11-04); about 200 from nas and 280 to nas in the 24 h study below.
- nuc <-> ugreen on the switch: 700-940 Mbit/s (iperf3 over Ziti; nuc's 1G port is the limit).

### Asymmetry and powerline tests, 2026-12-28

iperf3 direct on the LAN, 10 s runs, idle link:

| Path | Wi-Fi mesh | Powerline (devolo, clean) |
|---|---|---|
| nas -> nuc | 82-93, later 108 | 46-50 |
| nuc -> nas | 218-242, later 155-164 | 54-64 |
| nas -> ugreen | 65-77, later 157 | 50-53 |
| nuc <-> ugreen | 940 both ways (switch) | - |

- nas sends slowly to every host on the switch side; ugreen is not
  involved. These one-off values were low: the 24 h study below measured
  about twice as much. Internet downloads on nuc (Box -> 3000 AX) reach
  about 300 Mbit/s.
- The Box's 2.4 GHz link to the repeaters stayed idle under load, and the
  upstream rates it shows per repeater are not throughput (single digits
  while 75 Mbit/s flowed). The 6000's 5 GHz link runs at 80 MHz, the
  3000 AX's at 160 MHz.
- Cubic instead of BBR on nas is slower (43-63 Mbit/s at 400-600 ms RTT
  under load): a deep queue in front of the link, not TCP tuning.
- The later Wi-Fi values came after the mesh re-associated during the
  re-plugging; one sample each, to be confirmed.
- Powerline (devolo G.hn, PHY 309-460 Mbit/s) delivered about a sixth of
  its PHY rate with nas wired only through it. It loses to the Wi-Fi
  backhaul in both directions and has dropped to about 10 Mbit/s for
  hours before.
- **Never connect powerline adapters to both repeaters while their Wi-Fi
  backhaul is up.** That is a layer 2 loop (FRITZ devices run no STP); it
  pulled every nas path down to 19-52 Mbit/s and the FRITZ mesh view still
  showed only Wi-Fi links. A repeater on powerline must be set to
  "LAN-Brücke" so it has one uplink only.
- MoCA collides with the SAT IF band (950-2150 MHz) unless it uses band E
  (500-650 MHz); either way it needs a passive coax path between the two
  outlets, which is unknown in the attic.
- Remaining option: a tri-band FRITZ!Repeater 6700 Pro (not released yet)
  in place of the 6000 or between it and the Box. A dual-band repeater in
  between halves airtime; the mesh never picks the 1200 AX there anyway.

### 24 h study, 2026-12-28/29

speedtest-metrics on nuc and ugreen ran iperf3 against nas on the LAN
every 30 minutes (10 s each way, no round 03:00-07:30), 18:30 to 10:00.
Medians in Mbit/s:

| Path | 18-23 h | 00-03 h | 08-10 h |
|---|---|---|---|
| nas -> nuc | 185 | 229 | 202 |
| nuc -> nas | 274 | 277 | 297 |
| nas -> ugreen | 180 | 211 | 222 |
| ugreen -> nas | 281 | 296 | 299 |
| nuc <-> ugreen (switch, over Ziti) | 935 | - | 823 |

- The asymmetry is constant: nas sends about 25 % slower than it
  receives, in the evening, at night and in the morning. Household load
  costs about 20 % in the evening, so the cause is the radio path, not
  traffic.
- Which hop is slow (6000 -> Box or Box -> 3000 AX) cannot be told from
  these hosts: nothing that runs iperf3 is wired to the Box itself.
- Single bad samples (49-74 Mbit/s) are rare, one or two a day.
- Since 2026-12-29 the LAN round runs every 2 h and the Ziti round every
  hour (Grafana: Network map and Speedtest dashboards).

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
