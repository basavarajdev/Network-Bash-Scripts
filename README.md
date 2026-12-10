# Network-Bash-Scripts

Linux shell tools for Wi-Fi access-point setup, wireless observation, and
end-to-end network diagnostics. The scripts wrap standard utilities such as
`iw`, `tshark`, `iperf3`, `mtr`, `dig`, `nmap`, and `openssl`.

## Project Files

### Wi-Fi and access point

| File | Description |
|---|---|
| [wifi.sh](wifi.sh) | Wi-Fi interface status, monitor mode, packet capture, pcap protocol summary, and channel reference. |
| [wifi_monitor.sh](wifi_monitor.sh) | Standalone monitor/managed-mode switch. |
| [wifi_survey.sh](wifi_survey.sh) | Nearby access-point survey with BSSID, SSID, channel, signal, and security fields. |
| [spectrum_scan.sh](spectrum_scan.sh) | Driver-reported channel survey/noise data, where supported. |
| [deauth_watch.sh](deauth_watch.sh) | Passive monitor-mode logging of deauthentication/disassociation frames and beacons. |
| [hostap.bash](hostap.bash) | Launches the WPA3/802.11r example hostapd config. |
| [run_hostapd.sh](run_hostapd.sh) | Launches hostapd with a selected config and interface. |
| [hostapd.conf](hostapd.conf) | WPA2 configuration template with values to replace. |
| [hostapd-custom.conf](hostapd-custom.conf) | WPA2 example configuration; set a unique strong passphrase before use. |
| [hostapd_wpa3_ft_clean.conf](hostapd_wpa3_ft_clean.conf) | WPA3-SAE and 802.11r example configuration; validate hostapd build and client support. |
| [supplicant.conf](supplicant.conf) | Minimal wpa_supplicant build-time feature configuration, not a client connection profile. |

### Network diagnostics

| File | Description |
|---|---|
| [netcheck.sh](netcheck.sh) | Interface/IP/gateway/neighbors/DNS checks and optional ICMP reachability checks. |
| [bandwidth_test.sh](bandwidth_test.sh) | `iperf3` server/client throughput test. |
| [path_trace.sh](path_trace.sh) | Route/latency report using `mtr` or `traceroute`. |
| [dns_check.sh](dns_check.sh) | Compare DNS answers and query timing across resolvers. |
| [port_scan.sh](port_scan.sh) | `nmap` host discovery, with optional port scan. |
| [uptime_monitor.sh](uptime_monitor.sh) | Repeated ping check and outage log. |
| [tls_check.sh](tls_check.sh) | TLS certificate subject, issuer, and expiry check. |

## Requirements

- Linux, Bash, `iproute2`, and `iw`.
- A wireless adapter/driver that supports the requested mode (monitor or AP).
- Install only the tools needed for the commands you use: `hostapd`,
	`tshark`, `iperf3`, `mtr` or `traceroute`, `dnsutils` (`dig`), `nmap`, and
	`openssl`.
- Root privileges are required for changing wireless modes and packet capture.

## Examples

```bash
# Pick an available wireless interface and inspect it
./wifi.sh interfaces
./wifi.sh -i wlan0 status

# Survey nearby networks and check driver-reported channel conditions
sudo ./wifi_survey.sh wlan0
./spectrum_scan.sh wlan0

# Capture traffic, then summarize protocols in the resulting pcap
sudo ./wifi.sh -i wlan0 capture 6 60
./wifi.sh analyze data/raw/monitor_ch6_<timestamp>.pcap

# Check basic network health and compare DNS resolvers
./netcheck.sh
./dns_check.sh example.com

# Measure throughput: start server on one authorized LAN host, then client
./bandwidth_test.sh server
./bandwidth_test.sh client 192.168.1.20 20 5201 --reverse

# Trace a route, discover hosts on your own subnet, and check TLS expiry
./path_trace.sh 1.1.1.1
./port_scan.sh 192.168.1.0/24
./tls_check.sh example.com

# Run continuous observation; Ctrl+C stops and prints/logs a summary
sudo ./deauth_watch.sh wlan0 6
./uptime_monitor.sh 1.1.1.1 5 outages.log
```

`wifi.sh` defaults to `wlx503eaaac7bc7`; use `-i wlan0` or set
`WIFI_IFACE=wlan0` to select another interface. Standalone wireless scripts
accept the interface as their first argument. Run any script with `--help`
for its arguments.

## Safety and Limitations

- Use packet capture and `nmap` only on networks/devices you own or are
	authorized to assess. These scripts are diagnostic tools, not attack tools.
- `deauth_watch.sh` observes and logs frames; it does not transmit frames.
	Frame counts/observations alone cannot establish that an attack is occurring.
- A duplicate SSID/BSSID or a missing ping response is not proof of a rogue
	access point or outage. Roaming, filtering, and driver behavior can produce
	similar observations.
- `spectrum_scan.sh` displays survey counters exposed by the wireless driver;
	it is not a spectrum analyzer and may return no useful channel data.
- The example AP configs require review for your regulatory domain, adapter,
	hostapd build, and client capabilities. Replace all placeholder passphrases
	with strong unique secrets before use; do not commit real credentials.
- `wifi.sh analyze` uses `tshark` to summarize protocol hierarchy. A richer
	custom HTML/JSON WLAN analysis pipeline is not included.

## Workflow

```mermaid
flowchart LR
	A[Survey Wi-Fi] --> B[Check channel data]
	B --> C[Configure and run AP]
	C --> D[Observe wireless frames]
	C --> E[Check IP and gateway]
	E --> F[DNS]
	E --> G[Route and latency]
	E --> H[Throughput]
	E --> I[Host discovery]
	F --> J[TLS certificate]
	E --> K[Continuous uptime log]
```

See [LICENSE](LICENSE) for licensing terms.
