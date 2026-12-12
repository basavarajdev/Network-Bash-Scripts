# Network-Bash-Scripts

![CI](https://github.com/basavarajdev/Network-Bash-Scripts/actions/workflows/ci.yml/badge.svg)

Linux shell tools that answer one question: **where in the network stack is the
problem?** Each script checks one layer (Wi-Fi radio, link, addressing, DNS, path,
transport, HTTP/TLS, clock) and prints PASS/WARN/FAIL results with the likely cause.
`diagnose.sh` runs them bottom-up and tells you which layer fails first. The tools
wrap standard utilities (`iw`, `ip`, `dig`, `mtr`, `iperf3`, `nmap`, `tshark`,
`openssl`, `curl`) and add parsing, thresholds and baselines on top.

**Highlights**

- One command for a layered diagnosis: `./diagnose.sh`
- Wi-Fi: link health, neighbour survey with channel advice, airtime busy %, capture
  analysis, passive deauth watching with reason codes
- Network: IPv6, DHCP/rogue-DHCP, ARP spoofing hints, path MTU, packet-loss analysis,
  bufferbloat, DNS/HTTP/TLS/time checks, uptime monitoring with outage localisation
- Uniform contract: the same `--json` option and exit codes (0 ok, 1 warn, 2 fail) in
  every check, so scripts work in cron and monitoring
- Tested without hardware or root (`bats` suite with stubs), linted with `shellcheck`

## Documentation

| Document | Read it for |
|---|---|
| This README | Installation, usage of every script, examples, safety |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | **Which script to run for which problem**, how to read results, diagnostic bundle, cron examples |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Design, how the scripts connect, shared library, report/JSON model, thresholds, tests, how to extend |

## Quick start

```bash
git clone https://github.com/basavarajdev/Network-Bash-Scripts.git
cd Network-Bash-Scripts

# Install what you need (Debian/Ubuntu shown; see "Requirements" for the full matrix)
sudo apt install iproute2 iw iputils-ping dnsutils curl openssl mtr-tiny nmap \
                 iperf3 jq arping tshark

./diagnose.sh --help        # every script supports --help
./diagnose.sh               # layered diagnosis; add sudo for the duplicate-IP check
```

All scripts are executable and locate `lib/common.sh` relative to themselves, so you
can run them from any directory or symlink them (for example
`export PATH="$PWD:$PATH"`).

## Which script should I run?

| Problem | Start with |
|---|---|
| "Nothing works" / not sure where to start | `./diagnose.sh` |
| Wi-Fi slow, drops, weak signal | `./wifi_link.sh`, `./wifi_survey.sh`, `./spectrum_scan.sh` |
| Kicked off Wi-Fi / cannot authenticate | `./deauth_watch.sh`, `./wifi.sh capture` + `analyze` |
| No IP address / 169.254.x.x | `./dhcp_check.sh`, `./netcheck.sh` |
| Sites fail but ping works | `./dns_check.sh`, `./http_check.sh`, `./http_check.sh --captive` |
| Large transfers hang, VPN/PPPoE oddities | `./mtu_check.sh` |
| Certificate errors | `./tls_check.sh`, `./ntp_check.sh` |
| Slow under load, laggy calls | `./bandwidth_test.sh ... --bufferbloat` |
| Intermittent outages, ISP evidence | `./uptime_monitor.sh`, `./path_trace.sh` |
| IP conflict, ARP spoofing, rogue DHCP | `./arp_check.sh`, `./dhcp_check.sh --discover` |
| What is on my LAN / what changed | `./port_scan.sh --baseline` |

The full playbook, with what to look for in each result, is in
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Understanding the output

```text
$ ./netcheck.sh
Network diagnostics for eno1
[PASS] Link: eno1 is up (MTU 1500)
[INFO] NIC counters: drops rx=10 tx=0 (cumulative since boot)
[PASS] IPv4: address 15.77.16.67/22
[PASS] Gateway: default gateway 15.77.16.1 configured
[PASS] Gateway ping: 0.799 ms
[PASS] DNS: system resolver OK (max 175 ms)
[WARN] Internet ping: 1.1.1.1 100% loss; ICMP may be blocked

Summary: 5 passed, 1 warnings, 0 failed
$ echo $?
1
```

| Label | Meaning | Effect on exit code |
|---|---|---|
| `[PASS]` | Check succeeded | none |
| `[WARN]` | Worth a look, or inconclusive (for example ICMP filtered) | exit 1 |
| `[FAIL]` | Broken or out of range | exit 2 |
| `[INFO]` | Context only | none |

| Exit code | Meaning |
|---|---|
| `0` | All good |
| `1` | Warnings only |
| `2` | At least one failure |
| `64` | Usage error (bad option or argument) |
| `69` | Missing tool or interface |
| `77` | Needs root |

Add `--json` to any check-style script for one machine-readable document:

```bash
./netcheck.sh --json | jq '{status, warnings: [.checks[] | select(.status=="warn")], metrics}'
```

Findings are **hints, not proof**: each message names its innocent explanations
(ICMP filtering, CDN DNS, proxy ARP, roaming).

## Script reference

### Diagnostics

| Script | Synopsis | Useful options | Needs |
|---|---|---|---|
| [diagnose.sh](diagnose.sh) | `diagnose.sh [OPTIONS]` | `--host NAME` `--iface IF` `--skip a,b` `--continue` `--json` | sudo adds duplicate-IP check |
| [netcheck.sh](netcheck.sh) | `netcheck.sh [INTERFACE]` | `--json` | `ip`, `ping`, `getent`; `iw` for Wi-Fi signal |
| [arp_check.sh](arp_check.sh) | `arp_check.sh [OPTIONS] [INTERFACE]` | `--state FILE` `--no-state` | `ip`; `arping` + root for duplicate-IP |
| [dhcp_check.sh](dhcp_check.sh) | `dhcp_check.sh [OPTIONS] [INTERFACE]` | `--discover` (active, root, `nmap`) | `ip`; `nmcli` optional |
| [mtu_check.sh](mtu_check.sh) | `mtu_check.sh HOST` | `--json` | `ping`, `ip` |
| [path_trace.sh](path_trace.sh) | `path_trace.sh [OPTIONS] HOST [COUNT] [LOGFILE]` | `--names` `--baseline FILE` | `mtr` (analysis) or `traceroute` (raw) |
| [bandwidth_test.sh](bandwidth_test.sh) | `bandwidth_test.sh server [PORT]`<br>`bandwidth_test.sh client SERVER [DURATION] [PORT] [OPTIONS]` | `-t` `-p` `-u` `-b RATE` `-P N` `--reverse` `--bufferbloat` | `iperf3`; `jq` for summaries and `--json` |
| [port_scan.sh](port_scan.sh) | `port_scan.sh [OPTIONS] [CIDR] [PORTS]` | `--services` `--baseline FILE` | `nmap` |
| [dns_check.sh](dns_check.sh) | `dns_check.sh [OPTIONS] [HOSTNAME] [SERVER ...]` | `-t TYPE` `-n COUNT` `--slow MS` `--tcp` `--dnssec` `--dot` | `dig` (`--dot` needs BIND 9.18+) |
| [http_check.sh](http_check.sh) | `http_check.sh [OPTIONS] URL...` | `--warn-ms N` `--captive` `--captive-url URL` | `curl` |
| [tls_check.sh](tls_check.sh) | `tls_check.sh HOST [PORT] [WARN_DAYS] [OPTIONS]`<br>`tls_check.sh --file HOSTS.txt` | `--crit-days N` `--starttls PROTO` `--sni NAME` `--legacy` | `openssl` |
| [ntp_check.sh](ntp_check.sh) | `ntp_check.sh [OPTIONS] [NTP_SERVER]` | `--warn S` `--fail S` `--http-url URL` | `chronyc`, `ntpdate` or `curl` |
| [uptime_monitor.sh](uptime_monitor.sh) | `uptime_monitor.sh [OPTIONS] [TARGET] [INTERVAL] [LOGFILE]` | `-c N` `--dns NAME` `--no-dns` `--http URL` `--gateway IP` `--csv FILE` `--max-log BYTES` | `ping`, `getent`; `curl` for `--http` |

### Wi-Fi and access point

| Script | Synopsis | Useful options | Needs |
|---|---|---|---|
| [wifi_link.sh](wifi_link.sh) | `wifi_link.sh [OPTIONS] [INTERFACE]` | `--watch SECS` `-c COUNT` | `iw` |
| [wifi_survey.sh](wifi_survey.sh) | `wifi_survey.sh [OPTIONS] [INTERFACE]` | `--band 2.4\|5\|6` `--file FILE` | `iw`; root for a live scan |
| [spectrum_scan.sh](spectrum_scan.sh) | `spectrum_scan.sh [OPTIONS] [INTERFACE]` | `--file FILE` | `iw` |
| [wifi.sh](wifi.sh) | `wifi.sh [-i IFACE] COMMAND`<br>commands: `status` `interfaces` `channels` `capture [CH] [SECS]` `analyze PCAP` `monitor on [CH]\|off` | `analyze ... --json` | `iw`, `tshark`; root for monitor/capture |
| [deauth_watch.sh](deauth_watch.sh) | `deauth_watch.sh [OPTIONS] [IFACE] [CHANNEL] [LOGFILE]`<br>`deauth_watch.sh --replay FILE.pcap` | `--burst N` `--window S` `--beacons` `--json` | `tshark`; root for live mode |
| [wifi_monitor.sh](wifi_monitor.sh) | `wifi_monitor.sh [IFACE] [CHANNEL] [enable\|disable]` | | root |
| [run_hostapd.sh](run_hostapd.sh) | `run_hostapd.sh [IFACE] [CONFIG]` | | `hostapd`, root |
| [hostap.bash](hostap.bash) | `hostap.bash [IFACE]` (uses `hostapd_wpa3_ft_clean.conf`) | `HOSTAPD_CONFIG`, `HOSTAPD_BIN` env | `hostapd`, root |
| [hostapd.conf](hostapd.conf), [hostapd-custom.conf](hostapd-custom.conf), [hostapd_wpa3_ft_clean.conf](hostapd_wpa3_ft_clean.conf) | AP configuration templates | Replace placeholder passphrases first | |
| [supplicant.conf](supplicant.conf) | wpa_supplicant build-time feature file, not a connection profile | | |

### Shared pieces

| Path | Description |
|---|---|
| [lib/common.sh](lib/common.sh) | Shared helpers: exit codes, guards, interface discovery, JSON output, statistics, report API |
| [tests/](tests) | `bats` tests with stubs and fixtures (no network or root needed) |
| [docs/](docs) | Architecture and troubleshooting documents |

Every script prints its full options with `--help`.

## Requirements

- Linux, Bash 4.4+, `iproute2` and `iw`. Awk can be gawk or mawk.
- Install only the tools for the scripts you use:

| Tool | Debian/Ubuntu package | Used by |
|---|---|---|
| `ip` | `iproute2` | nearly everything |
| `iw` | `iw` | Wi-Fi scripts, `netcheck.sh` signal |
| `ping` | `iputils-ping` | `netcheck`, `mtu_check`, `uptime_monitor`, `bandwidth_test --bufferbloat` |
| `dig` | `dnsutils` | `dns_check.sh` |
| `curl` | `curl` | `http_check`, `ntp_check` fallback, `uptime_monitor --http` |
| `openssl` | `openssl` | `tls_check.sh` |
| `mtr` / `traceroute` | `mtr-tiny` / `traceroute` | `path_trace.sh` |
| `iperf3`, `jq` | `iperf3`, `jq` | `bandwidth_test.sh` |
| `nmap` | `nmap` | `port_scan.sh`, `dhcp_check.sh --discover` |
| `arping` | `arping` or `iputils-arping` (both supported) | `arp_check.sh` duplicate-IP |
| `tshark` | `tshark` | `wifi.sh capture/analyze`, `deauth_watch.sh` |
| `hostapd` | `hostapd` | `run_hostapd.sh`, `hostap.bash` |
| `chronyc` / `ntpdate`, `nmcli` | `chrony` / `ntpdate`, `network-manager` | optional: `ntp_check.sh`, `dhcp_check.sh` |

- A wireless adapter and driver that support the requested mode (monitor or AP).
- **Root** is needed for: monitor mode, packet capture, live Wi-Fi scans, the
  duplicate-IP probe, `dhcp_check.sh --discover`, and running hostapd. Everything else
  runs unprivileged.

## Examples

```bash
# 1. Layered diagnosis (sudo adds the duplicate-IP check)
sudo ./diagnose.sh --host example.com
./diagnose.sh --json --skip mtu,time > report.json

# 2. Wi-Fi: link health, neighbours, airtime
./wifi.sh interfaces
./wifi_link.sh                     # signal, bitrate, retry ratio, beacon loss
./wifi_link.sh --watch 2 -c 60     # flags roams and disconnects
sudo ./wifi_survey.sh --band 2.4   # includes a channel recommendation
./spectrum_scan.sh                 # busy % and least-busy channel

# 3. Wi-Fi: capture and analyse
sudo ./wifi.sh capture 6 60
./wifi.sh analyze data/raw/monitor_ch6_<timestamp>.pcap
./deauth_watch.sh --replay data/raw/monitor_ch6_<timestamp>.pcap --burst 5
sudo ./deauth_watch.sh wlan0 6 --burst 10 --window 10        # live, passive

# 4. Name resolution, web, certificates, clock
./dns_check.sh --dnssec example.com
./http_check.sh https://example.com --warn-ms 1000
./http_check.sh --captive
./tls_check.sh example.com 443 30 --legacy
./tls_check.sh --file endpoints.txt --json
./ntp_check.sh

# 5. LAN-level checks
sudo ./arp_check.sh
./dhcp_check.sh
sudo ./dhcp_check.sh --discover    # active probe: authorised networks only
./mtu_check.sh 192.168.1.1

# 6. Throughput, bufferbloat, UDP quality (server on one host, client on another)
./bandwidth_test.sh server
./bandwidth_test.sh client 192.168.1.20 -t 20 -P 4 --reverse --bufferbloat
./bandwidth_test.sh client 192.168.1.20 -u -b 50M

# 7. Path analysis and baselines (first run saves, later runs compare)
./path_trace.sh --baseline route.base example.com 30
./port_scan.sh --baseline lan.base 192.168.1.0/24
./port_scan.sh --services 192.168.1.0/24 22,80,443

# 8. Continuous monitoring: Ctrl+C prints a latency/loss summary per layer
./uptime_monitor.sh --http https://example.com --csv probes.csv 1.1.1.1 5 outages.log
```

### Interface selection

Wireless scripts pick the interface in this order: explicit argument (`-i wlan0` for
`wifi.sh`), then the `WIFI_IFACE` environment variable, then the first interface
reported by `iw dev`. Network scripts default to the interface of the default route.

```bash
WIFI_IFACE=wlan0 ./wifi_link.sh
./netcheck.sh eth0
```

### Files the scripts create

| File | Created by | Notes |
|---|---|---|
| `data/raw/monitor_chN_<time>.pcap` | `wifi.sh capture` | Packet captures, can contain sensitive data |
| `deauth_watch_<time>.log` | `deauth_watch.sh` | Event log (JSON lines with `--json`) |
| `uptime_monitor.log` (+ `.1`) | `uptime_monitor.sh` | Rotates at 5 MB (`--max-log`) |
| `--csv FILE` | `uptime_monitor.sh` | `timestamp,layer,ok,value_ms` |
| `--baseline FILE` | `path_trace.sh`, `port_scan.sh` | Created on first use, compared afterwards |
| `~/.local/state/network-bash-scripts/gateway-<iface>` | `arp_check.sh` | Gateway MAC memory; `--state` / `--no-state`; delete after a deliberate router change |

### Automation

Exit codes make the checks usable from cron, systemd timers and monitoring:

```bash
*/5 * * * * /opt/Network-Bash-Scripts/netcheck.sh >/dev/null || logger -t netcheck "exit $?"
0 7 * * *   /opt/Network-Bash-Scripts/tls_check.sh --file /etc/endpoints.txt --json > /var/log/tls.json
```

More examples, including a one-shot diagnostic bundle for support tickets, are in
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md#17-collect-a-diagnostic-bundle).

## Safety and limitations

- Use packet capture and `nmap` only on networks and devices you own or are
  authorised to assess. These are diagnostic tools, not attack tools.
- `deauth_watch.sh` only observes and logs frames; it never transmits. A burst alert
  can also be roaming or AP load shedding.
- Active probes: `dhcp_check.sh --discover` (one broadcast), `arp_check.sh`
  (duplicate-IP probe), `port_scan.sh`, `mtu_check.sh` and `bandwidth_test.sh`
  generate traffic; run them only where you are authorised.
- Heuristics such as "gateway MAC reuse", "ICMP rate limiting" or "PMTU black hole"
  are hints with documented false-positive causes (proxy ARP, CDNs, filtered ICMP),
  not proof. A duplicate SSID/BSSID or a missing ping reply does not prove a rogue AP
  or an outage.
- `spectrum_scan.sh` shows survey counters exposed by the driver; it is not a spectrum
  analyser and may return no data.
- `wifi.sh analyze` reports summary statistics from `tshark`; it does not decrypt
  traffic or validate individual handshakes.
- Capture files, logs and JSON reports can contain SSIDs, BSSIDs and IP addresses;
  review them before sharing.
- The example AP configs need review for your regulatory domain, adapter, hostapd build
  and client capabilities. Replace placeholder passphrases with strong unique secrets;
  never commit real credentials.

## Development

```bash
shellcheck -x -S style *.sh hostap.bash lib/common.sh tests/stubs/* tests/test_helper.bash
bats tests          # uses stubs and fixtures; no root, hardware or internet needed
```

New check-style scripts should source `lib/common.sh`, use the report API
(`report_init`, `add_check`, `set_metric`, `report_finish`) and follow the exit-code
convention. CI runs both commands on every push. The extension guide is in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#9-extending-the-toolkit).

## License

See [LICENSE](LICENSE) for licensing terms.
