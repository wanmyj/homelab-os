package main

import (
	"context"
	"regexp"
	"strconv"
	"strings"
	"time"

	"homelab-agent/internal/config"
	"homelab-agent/internal/sysx"
)

var (
	localStation = regexp.MustCompile(`^([[:xdigit:]:]{17})\s+(-?\d+) dBm / (-?\d+) dBm \(SNR (-?\d+)\)`)
	localLink    = regexp.MustCompile(`^(?:RX|TX):\s+([0-9.]+) MBit/s`)
	localWidth   = regexp.MustCompile(`width: (\d+) MHz`)
)

// OpenWrt iwinfo uses one station header followed by separate RX/TX lines.
// A PHY link rate is not a measurement of current traffic.
func parseLocalStations(raw string, radio RadioTelemetry, rule config.APRadioRule, clients map[string]apClientInfo) int {
	var mac string
	count := 0
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if m := localStation.FindStringSubmatch(line); m != nil {
			mac = strings.ToUpper(m[1])
			rssi, _ := strconv.Atoi(m[2])
			snr, _ := strconv.Atoi(m[4])
			clients[mac] = apClientInfo{Ifname: rule.Ifname, UplinkNode: rule.UplinkNode, Band: rule.Band,
				SSID: radio.SSID, SignalDbm: rssi, SNR: snr, Online: true}
			count++
		} else if m := localLink.FindStringSubmatch(line); m != nil && mac != "" {
			speed, _ := strconv.ParseFloat(m[1], 64)
			client := clients[mac]
			client.LinkSpeedMbps = max(client.LinkSpeedMbps, int(speed+0.5))
			clients[mac] = client
		}
	}
	return count
}

// Station counters are from the AP perspective: RX is the client's upload.
func readStationCounters(raw string, clients map[string]apClientInfo) {
	var mac string
	var rx, tx bool
	for _, line := range strings.Split(raw, "\n") {
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		if f[0] == "Station" {
			mac = strings.ToUpper(f[1])
			rx, tx = false, false
			continue
		}
		c, found := clients[mac]
		if !found || len(f) < 3 {
			continue
		}
		value, err := strconv.ParseUint(f[2], 10, 64)
		if err != nil {
			continue
		}
		switch f[0] + " " + f[1] {
		case "rx bytes:":
			c.StationRX, rx = value, true
		case "tx bytes:":
			c.StationTX, tx = value, true
		case "connected time:":
			c.UptimeSec = int64(value)
		default:
			continue
		}
		c.StationCounters = rx && tx
		clients[mac] = c
	}
}

func applyLocalNeighbors(radio *RadioTelemetry, raw string) {
	var own bool
	var freq int
	for _, line := range strings.Split(raw, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		switch fields[0] {
		case "BSS":
			own = isOwnMeshBSSID(fields[1])
			freq = 0
		case "freq:":
			mhz, _ := strconv.ParseFloat(fields[1], 64)
			freq = int(mhz)
		case "signal:":
			dbm, err := strconv.ParseFloat(fields[1], 64)
			if own || freq != wifiChannelToFreqMHz(radio.Channel) || err != nil || dbm >= 0 {
				continue
			}
			radio.CoChannelExternal++
			if dbm >= -75 {
				radio.StrongNeighbors++
			}
			if radio.StrongestDbm == 0 || int(dbm) > radio.StrongestDbm {
				radio.StrongestDbm = int(dbm)
			}
		}
	}
}

func readLocalAP(parent context.Context, ap config.APNode) ([]RadioTelemetry, map[string]apClientInfo, bool) {
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	clients := make(map[string]apClientInfo)
	var radios []RadioTelemetry
	for _, rule := range ap.Radios {
		if !regexpIface(rule.Ifname) || strings.HasPrefix(rule.Ifname, "-") {
			continue
		}
		info, err := sysx.Command(ctx, "iwinfo", rule.Ifname, "info").Output()
		if err != nil {
			continue
		}
		radio := RadioTelemetry{Iface: rule.Ifname}
		for _, line := range strings.Split(string(info), "\n") {
			applyRadioInfoLine(&radio, strings.TrimSpace(line))
		}
		if radio.Channel == 0 {
			continue
		}
		if raw, err := sysx.Command(ctx, "iw", "dev", rule.Ifname, "info").Output(); err == nil {
			if m := localWidth.FindStringSubmatch(string(raw)); m != nil {
				radio.WidthMHz, _ = strconv.Atoi(m[1])
			}
		}
		raw, err := sysx.Command(ctx, "iwinfo", rule.Ifname, "assoclist").Output()
		if err != nil {
			continue
		}
		radio.ClientsCount = parseLocalStations(string(raw), radio, rule, clients)
		if stats, err := sysx.Command(ctx, "iw", "dev", rule.Ifname, "station", "dump").Output(); err == nil {
			readStationCounters(string(stats), clients)
		}
		// Read the kernel's existing BSS cache. Never request an active scan.
		if cache, err := sysx.Command(ctx, "iw", "dev", rule.Ifname, "scan", "dump").Output(); err == nil {
			applyLocalNeighbors(&radio, string(cache))
		}
		radios = append(radios, radio)
	}
	return radios, clients, len(radios) > 0
}
