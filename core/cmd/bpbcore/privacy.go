// The location-trace mask: optional, session-scoped system changes that keep apps and
// services (Google, Antigravity and the like) from recognising the real location even when
// the IP is hidden:
//   - the Windows time zone (apps read the local zone — a Tehran zone next to a US IP is a
//     plain giveaway);
//   - Windows Location Services (Wi-Fi/GPS geolocation of the machine).
// Each mask saves what it changed, restores it when the session ends (stopSync) and, when
// the app or the service dies hard, at the next session's start (the saved state also sits
// in <dir>/privacy_mask.json). Only VPN mode offers the mask: applying it needs the
// elevated service, and Proxy mode never elevates.
package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
)

// privacyOptions is what the app asked to mask while connected (startOptions.privacy).
type privacyOptions struct {
	Timezone     bool   `json:"timezone"`
	TimezoneZone string `json:"timezoneZone"`
	Location     bool   `json:"location"`
}

// savedPrivacy is what one mask changed, persisted across service restarts.
type savedPrivacy struct {
	// The full previous DYNAMIC_TIME_ZONE_INFORMATION, base64-encoded (432 bytes), only
	// when we changed the time zone.
	Timezone []byte `json:"timezone,omitempty"`
	// The Location Services pieces we touched (Windows).
	Location *savedLocation `json:"location,omitempty"`
}

type savedLocation struct {
	Consent        string `json:"consent"`
	PolicyExisted  bool   `json:"policyExisted"`
	ServiceRunning bool   `json:"serviceRunning"`
}

// privacyMask owns the session's mask: what is applied and what to put back.
type privacyMask struct {
	mu      sync.Mutex
	applied *savedPrivacy
	// The masks' own errors, for privacyStatus (the connection never fails for them).
	notes []string
}

// apply ends any leftover from a dead session first (restore), then applies the masks the
// app asked for. Errors are collected and logged, never fatal: a mask that cannot be
// applied just does not hide that trace.
func (m *privacyMask) apply(opts *startOptions, dir string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.notes = nil
	if leftover, errText := loadSavedPrivacy(dir); errText != "" {
		m.note("leftover check: " + errText)
	} else if leftover != nil {
		restorePrivacy(leftover)
		m.note("restored a leftover mask from a previous session")
		clearSavedPrivacy(dir)
	}
	if opts == nil || opts.Privacy == nil {
		return
	}
	var opts_ privacyOptions
	if err := json.Unmarshal([]byte(*opts.Privacy), &opts_); err != nil {
		m.note("options: " + err.Error())
		return
	}
	saved := &savedPrivacy{}
	if opts_.Timezone {
		raw, errText := maskTimezone(opts_.TimezoneZone)
		if errText != "" {
			m.note("time zone: " + errText)
		} else {
			saved.Timezone = raw
		}
	}
	if opts_.Location {
		loc, errText := maskLocation()
		if errText != "" {
			m.note("location: " + errText)
		} else {
			saved.Location = loc
		}
	}
	if saved.Timezone == nil && saved.Location == nil {
		return
	}
	if errText := saveSavedPrivacy(dir, saved); errText != "" {
		m.note("persisting the mask state: " + errText)
	}
	m.applied = saved
}

// restore undoes the session's masks (stopSync); safe when nothing was applied.
func (m *privacyMask) restore() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.applied == nil {
		return
	}
	restorePrivacy(m.applied)
	m.applied = nil
	m.notes = nil
}

// status is the privacyStatus answer: what the system reports right now and what the mask
// did this session.
func (m *privacyMask) status() map[string]any {
	m.mu.Lock()
	applied, notes := m.applied, m.notes
	m.mu.Unlock()
	maskedTimezone, maskedLocation := false, false
	if applied != nil {
		maskedTimezone, maskedLocation = applied.Timezone != nil, applied.Location != nil
	}
	timezone, location := systemPrivacy()
	status := map[string]any{
		"maskedTimezone":  maskedTimezone,
		"maskedLocation":  maskedLocation,
		"maskedAny":       maskedTimezone || maskedLocation,
		"notes":           notes,
	}
	for k, v := range timezone {
		status["tz."+k] = v
	}
	for k, v := range location {
		status["location."+k] = v
	}
	return status
}

func (m *privacyMask) note(text string) { m.notes = append(m.notes, text) }

func restorePrivacy(saved *savedPrivacy) {
	if saved.Timezone != nil {
		if errText := restoreTimezone(saved.Timezone); errText != "" {
			logf("privacy restore: time zone: %s", errText)
		}
	}
	if saved.Location != nil {
		if errText := restoreLocation(saved.Location); errText != "" {
			logf("privacy restore: location: %s", errText)
		}
	}
}

// The mask state file: <dir>/privacy_mask.json. It survives a hard kill so the next
// session's apply() can undo what the dead one left behind.
const privacyMaskFile = "privacy_mask.json"

func privacyMaskPath(dir string) string { return filepath.Join(dir, privacyMaskFile) }

func loadSavedPrivacy(dir string) (*savedPrivacy, string) {
	data, err := os.ReadFile(privacyMaskPath(dir))
	if os.IsNotExist(err) {
		return nil, ""
	}
	if err != nil {
		return nil, err.Error()
	}
	var saved savedPrivacy
	if err := json.Unmarshal(data, &saved); err != nil {
		return nil, err.Error()
	}
	if len(saved.Timezone) == 0 && saved.Location == nil {
		return nil, ""
	}
	return &saved, ""
}

func saveSavedPrivacy(dir string, saved *savedPrivacy) string {
	data, err := json.Marshal(saved)
	if err == nil {
		err = os.WriteFile(privacyMaskPath(dir), data, 0o600)
	}
	if err != nil {
		return err.Error()
	}
	return ""
}

func clearSavedPrivacy(dir string) { _ = os.Remove(privacyMaskPath(dir)) }
