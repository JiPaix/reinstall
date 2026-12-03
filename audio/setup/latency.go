package main

import (
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// Players delay the picture by the latency an output announces, and a
// Bluetooth device's share of it is whatever the device declares. When that is
// wrong the sound trails the picture. Nothing is asked: an output whose model
// is in the database gets the offset that makes the announced latency true,
// set by audio-watch when the device appears (a WirePlumber rule can't: the
// offset depends on the sample rate, known only once the device has connected).

//go:embed latencydb.json
var embeddedLatencyDB []byte

// LatencyEntry is the measured delay error of one device model.
type LatencyEntry struct {
	// ID and Device match a device as in EQEntry.
	ID     string `json:"id"`
	Device string `json:"device,omitempty"`
	Name   string `json:"name"`
	Source string `json:"source,omitempty"`
	// OffsetMs is what to add to the announced latency, per sample rate of
	// the output: a headset buffers so many samples, so its delay in time
	// follows the rate picked when it connects. A rate that isn't listed
	// leaves the offset as it is.
	OffsetMs map[int]int `json:"offset_ms"`
}

// RateOffset and Latency feed the audio-watch template.
type RateOffset struct {
	Rate int
	Usec int
}
type Latency struct {
	Sink    string
	Offsets []RateOffset // by rate
}

// userLatencyDBPath is an optional database of the same format, read on top
// of the embedded one, as for the correction EQs.
func userLatencyDBPath() string {
	h, _ := os.UserHomeDir()
	return filepath.Join(h, ".config/soundbar-setup/latencydb.json")
}

func parseLatencyDB(b []byte, from string) ([]LatencyEntry, error) {
	var entries []LatencyEntry
	if err := json.Unmarshal(b, &entries); err != nil {
		return nil, fmt.Errorf("%s: %w", from, err)
	}
	for _, e := range entries {
		if e.ID == "" || len(e.OffsetMs) == 0 {
			return nil, fmt.Errorf("%s: entry %q needs an id and offset_ms", from, e.Name)
		}
		for rate, ms := range e.OffsetMs {
			// pactl takes the offset in microseconds; a second either way is
			// already far past any real device.
			if rate <= 0 || ms < -1000 || ms > 1000 {
				return nil, fmt.Errorf("%s: %s: bad offset %d ms at %d Hz (rate above 0, offset within a second)", from, e.ID, ms, rate)
			}
		}
	}
	return entries, nil
}

// loadLatencyDB returns the user's entries followed by the embedded ones, so
// the first match is the user's.
func loadLatencyDB() ([]LatencyEntry, error) {
	db, err := parseLatencyDB(embeddedLatencyDB, "embedded latencydb.json")
	if err != nil {
		return nil, err
	}
	b, err := os.ReadFile(userLatencyDBPath())
	if errors.Is(err, fs.ErrNotExist) {
		return db, nil
	}
	if err != nil {
		return nil, err
	}
	user, err := parseLatencyDB(b, userLatencyDBPath())
	if err != nil {
		return nil, err
	}
	return append(user, db...), nil
}

// findLatency returns the entry for an output, if its model has one.
func findLatency(db []LatencyEntry, o Output) (LatencyEntry, bool) {
	if o.Model == "" {
		return LatencyEntry{}, false
	}
	for _, e := range db {
		if e.ID == o.Model && (e.Device == "" || e.Device == o.Desc) {
			return e, true
		}
	}
	return LatencyEntry{}, false
}

// offsets lists an entry's offsets by rate.
func (e LatencyEntry) offsets() []RateOffset {
	out := make([]RateOffset, 0, len(e.OffsetMs))
	for rate, ms := range e.OffsetMs {
		out = append(out, RateOffset{rate, ms * 1000})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Rate < out[j].Rate })
	return out
}

// latencies lists the ranked outputs audio-watch sets an offset on.
func latencies(c Choices) ([]Latency, error) {
	db, err := loadLatencyDB()
	if err != nil {
		return nil, err
	}
	var out []Latency
	for _, o := range c.Outputs {
		if e, ok := findLatency(db, o); ok {
			out = append(out, Latency{o.Sink, e.offsets()})
		}
	}
	return out, nil
}

// latencyLabel is " — delay corrected: +105 ms at 48 kHz, …" for an output
// that gets an offset. As for correctionLabel, a broken user database only
// costs the label here: Render reports it.
func latencyLabel(o Output) string {
	db, err := loadLatencyDB()
	if err != nil {
		return ""
	}
	e, ok := findLatency(db, o)
	if !ok {
		return ""
	}
	var parts []string
	for _, ro := range e.offsets() {
		parts = append(parts, fmt.Sprintf("%+d ms at %g kHz", ro.Usec/1000, float64(ro.Rate)/1000))
	}
	return " — delay corrected: " + strings.Join(parts, ", ")
}
