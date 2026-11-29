//go:build windows

// The Windows side of the location-trace mask: the system time zone (kernel32's dynamic
// time-zone API, the registry's time-zone database) and Windows Location Services (the
// ConsentStore toggle, the DisableLocation policy and the lfsvc service).
package main

import (
	"fmt"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

// dynamicTZI is Windows' DYNAMIC_TIME_ZONE_INFORMATION (432 bytes): the bias, the
// standard/daylight names and switch dates, the registry zone key name and the dynamic-DST
// switch.
type dynamicTZI struct {
	Bias                        int32
	StandardName                [64]uint16
	StandardDate                systemTime
	StandardBias                int32
	DaylightName                [64]uint16
	DaylightDate                systemTime
	DaylightBias                int32
	TimeZoneKeyName             [128]uint16
	DynamicDaylightTimeDisabled int32
}

type systemTime struct {
	Year, Month, DayOfWeek, Day, Hour, Minute, Second, Milliseconds uint16
}

var (
	kernel32        = windows.NewLazySystemDLL("kernel32.dll")
	procGetDynamic  = kernel32.NewProc("GetDynamicTimeZoneInformation")
	procSetDynamic  = kernel32.NewProc("SetDynamicTimeZoneInformation")
)

const (
	timeZonesKey = `SOFTWARE\Microsoft\Windows NT\CurrentVersion\Time Zones`
	consentKey   = `SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location`
	policyKey    = `SOFTWARE\Policies\Microsoft\Windows\LocationAndSensors`
	locationSvc  = "lfsvc"
)

// systemPrivacy is the privacyStatus's live snapshot: the zone the system reports and the
// Location Services state. Readable without elevation.
func systemPrivacy() (map[string]any, map[string]any) {
	var dtzi dynamicTZI
	// GetDynamicTimeZoneInformation returns 0 when the zone has no daylight time (UTC and
	// the like) — that is not an error; the struct is filled either way.
	procGetDynamic.Call(uintptr(unsafe.Pointer(&dtzi)))
	tz := map[string]any{
		"zone":   utf16String(dtzi.TimeZoneKeyName[:]),
		"biased": utcOffsetMinutes(dtzi) != 0,
		"offset": utcOffsetMinutes(dtzi),
		"now":    time.Now().Format("-07:00"),
	}
	loc := map[string]any{"consent": "Allow", "policy": false, "serviceRunning": false}
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, consentKey, registry.QUERY_VALUE); err == nil {
		value, _, _ := key.GetStringValue("Value")
		key.Close()
		if value != "" {
			loc["consent"] = value
		}
	}
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, policyKey, registry.QUERY_VALUE); err == nil {
		value, _, err := key.GetIntegerValue("DisableLocation")
		key.Close()
		loc["policy"] = err == nil && value != 0
	}
	if m, err := mgr.Connect(); err == nil {
		if s, err := m.OpenService(locationSvc); err == nil {
			defer s.Close()
			if state, err := s.Query(); err == nil {
				loc["serviceRunning"] = state.State == svc.Running
			}
		}
	}
	return tz, loc
}

// utcOffsetMinutes is the zone's current bias: UTC - local, in minutes. UTC stays 0 all
// year; a masked zone (say Pacific) reads as its standard/daylight bias.
func utcOffsetMinutes(dtzi dynamicTZI) int {
	bias := int(dtzi.Bias)
	if daylightsInEffect(&dtzi) {
		bias += int(dtzi.DaylightBias)
	} else {
		bias += int(dtzi.StandardBias)
	}
	return bias
}

// daylightsInEffect reports whether the zone is in its daylight period right now (a
// real zone's switch dates use the month + 1st-5th weekday form).
func daylightsInEffect(dtzi *dynamicTZI) bool {
	if dtzi.DaylightDate.Month == 0 || dtzi.StandardDate.Month == 0 {
		return false
	}
	now := time.Now()
	year := now.Year()
	dlStart := timeFromSystemTime(&dtzi.DaylightDate, year)
	stdStart := timeFromSystemTime(&dtzi.StandardDate, year)
	if dlStart.After(stdStart) {
		return now.After(dlStart) || now.Before(stdStart)
	}
	return now.After(dlStart) && now.Before(stdStart)
}

// timeFromSystemTime builds a time.Time for this year's DST switch date (the month+day the
// zone registry stores; 0-day means "the given day of week, 1-5, of the month").
func timeFromSystemTime(st *systemTime, year int) time.Time {
	if st.Month == 0 {
		return time.Date(year, 1, 1, 0, 0, 0, 0, time.UTC)
	}
	day := int(st.Day)
	if day == 0 { // "first <weekday> of the month" style; not used by real zones (1-5)
		day = 1
	}
	return time.Date(year, time.Month(st.Month), day,
		int(st.Hour), int(st.Minute), int(st.Second), int(st.Milliseconds)*1_000_000, time.UTC)
}

func utf16String(u []uint16) string {
	for i, c := range u {
		if c == 0 {
			return syscall.UTF16ToString(u[:i])
		}
	}
	return syscall.UTF16ToString(u)
}

// maskTimezone switches the system to [zone] (a registry zone key name, e.g. "UTC" or
// "Pacific Standard Time") and returns the previous zone's raw struct for the restore.
func maskTimezone(zone string) ([]byte, string) {
	if zone == "" {
		zone = "UTC"
	}
	var current dynamicTZI
	// 0 is a valid answer (the zone has no daylight time); the struct is filled either way.
	procGetDynamic.Call(uintptr(unsafe.Pointer(&current)))
	currentRaw, err := marshalTZI(&current)
	if err != nil {
		return nil, err.Error()
	}
	if utf16String(current.TimeZoneKeyName[:]) == zone {
		return nil, "" // already there: nothing to mask (nothing to restore either)
	}
	target, errText := zoneFromRegistry(zone)
	if errText != "" {
		return nil, errText
	}
	if ret, _, callErr := procSetDynamic.Call(uintptr(unsafe.Pointer(target))); ret == 0 {
		return nil, fmt.Sprintf("setting the time zone failed: %v", callErr)
	}
	return currentRaw, ""
}

// restoreTimezone re-applies the saved zone struct verbatim.
func restoreTimezone(raw []byte) string {
	var saved dynamicTZI
	if errText := unmarshalTZI(raw, &saved); errText != "" {
		return errText
	}
	if ret, _, callErr := procSetDynamic.Call(uintptr(unsafe.Pointer(&saved))); ret == 0 {
		return fmt.Sprintf("restoring the time zone failed: %v", callErr)
	}
	return ""
}

// zoneFromRegistry builds the target zone's struct from the registry database
// (HKLM\...\Time Zones\<zone>: the TZI biases/dates plus the Std/Dlt display names).
func zoneFromRegistry(zone string) (*dynamicTZI, string) {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, timeZonesKey+`\`+zone, registry.QUERY_VALUE)
	if err != nil {
		return nil, fmt.Sprintf("unknown time zone %q", zone)
	}
	defer key.Close()
	tzi, _, err := key.GetBinaryValue("TZI")
	if err != nil || len(tzi) != 44 {
		return nil, fmt.Sprintf("time zone %q: bad TZI data", zone)
	}
	std, _, _ := key.GetStringValue("Std")
	dlt, _, _ := key.GetStringValue("Dlt")
	dtzi := &dynamicTZI{
		Bias:           int32(le32(tzi[0:])),
		StandardBias:   int32(le32(tzi[4:])),
		DaylightBias:   int32(le32(tzi[8:])),
		StandardDate:   systemTimeFrom(tzi[12:28]),
		DaylightDate:   systemTimeFrom(tzi[28:44]),
	}
	copyUtf16(dtzi.StandardName[:], std)
	copyUtf16(dtzi.DaylightName[:], dlt)
	copyUtf16(dtzi.TimeZoneKeyName[:], zone)
	return dtzi, ""
}

func le32(b []byte) uint32 {
	return uint32(b[0]) | uint32(b[1])<<8 | uint32(b[2])<<16 | uint32(b[3])<<24
}

func systemTimeFrom(b []byte) systemTime {
	return systemTime{
		Year: uint16(le32(b[0:])) & 0xffff, Month: uint16(le32(b[2:])) & 0xffff,
		DayOfWeek: uint16(le32(b[4:])) & 0xffff, Day: uint16(le32(b[6:])) & 0xffff,
		Hour: uint16(le32(b[8:])) & 0xffff, Minute: uint16(le32(b[10:])) & 0xffff,
		Second: uint16(le32(b[12:])) & 0xffff, Milliseconds: uint16(le32(b[14:])) & 0xffff,
	}
}

func copyUtf16(dst []uint16, s string) {
	u, _ := syscall.UTF16FromString(s)
	copy(dst, u)
	for i := range dst {
		if dst[i] == 0 && i > 0 {
			break
		}
	}
}

func marshalTZI(dtzi *dynamicTZI) ([]byte, error) {
	size := unsafe.Sizeof(*dtzi)
	return unsafe.Slice((*byte)(unsafe.Pointer(dtzi)), size), nil
}

func unmarshalTZI(raw []byte, dtzi *dynamicTZI) string {
	if len(raw) != int(unsafe.Sizeof(*dtzi)) {
		return "bad saved time-zone data"
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(dtzi)), unsafe.Sizeof(*dtzi)), raw)
	return ""
}

// maskLocation turns Windows Location Services off: the ConsentStore master toggle to Deny,
// the DisableLocation policy, and the lfsvc service stopped. Returns what it changed.
func maskLocation() (*savedLocation, string) {
	saved := &savedLocation{Consent: "Allow"}
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, consentKey, registry.QUERY_VALUE); err == nil {
		value, _, err := key.GetStringValue("Value")
		key.Close()
		if err == nil && value != "" {
			saved.Consent = value
		}
	}
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, policyKey, registry.QUERY_VALUE); err == nil {
		_, _, err := key.GetIntegerValue("DisableLocation")
		key.Close()
		saved.PolicyExisted = err == nil
	}
	if m, err := mgr.Connect(); err == nil {
		if s, err := m.OpenService(locationSvc); err == nil {
			if state, err := s.Query(); err == nil {
				saved.ServiceRunning = state.State == svc.Running
			}
			s.Close()
		}
		m.Disconnect()
	}

	if errText := setRegistryString(consentKey, "Value", "Deny"); errText != "" {
		return nil, errText
	}
	if errText := setRegistryDWord(policyKey, "DisableLocation", 1); errText != "" {
		return nil, errText
	}
	if saved.ServiceRunning {
		if errText := stopService(locationSvc); errText != "" {
			// The policy and the consent already deny every location request; a busy
			// lfsvc (some builds refuse to stop) does not undo that.
			return saved, ""
		}
	}
	return saved, ""
}

// restoreLocation puts the saved pieces back.
func restoreLocation(saved *savedLocation) string {
	if errText := setRegistryString(consentKey, "Value", saved.Consent); errText != "" {
		return errText
	}
	if !saved.PolicyExisted {
		if key, err := registry.OpenKey(registry.LOCAL_MACHINE, policyKey, registry.SET_VALUE); err == nil {
			_ = key.DeleteValue("DisableLocation")
			key.Close()
		}
	}
	if saved.ServiceRunning {
		if errText := startService(locationSvc); errText != "" {
			return errText
		}
	}
	return ""
}

func setRegistryString(path, name, value string) string {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.SET_VALUE)
	if err != nil {
		return err.Error()
	}
	defer key.Close()
	return valueOf(key.SetStringValue(name, value))
}

func setRegistryDWord(path, name string, value uint32) string {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.SET_VALUE)
	if err != nil {
		return err.Error()
	}
	defer key.Close()
	return valueOf(key.SetDWordValue(name, value))
}

func valueOf(err error) string {
	if err != nil {
		return err.Error()
	}
	return ""
}

func stopService(name string) string {
	m, err := mgr.Connect()
	if err != nil {
		return err.Error()
	}
	defer m.Disconnect()
	s, err := m.OpenService(name)
	if err != nil {
		return "" // not installed: nothing to stop
	}
	defer s.Close()
	// mgr.Service has no Stop(): send the stop control and wait for the state change.
	if _, err := s.Control(svc.Stop); err != nil {
		return err.Error()
	}
	deadline := time.Now().Add(20 * time.Second)
	for {
		state, err := s.Query()
		if err != nil {
			return err.Error()
		}
		if state.State != svc.StopPending && state.State != svc.Running {
			return ""
		}
		if state.State == svc.Stopped {
			return ""
		}
		if time.Now().After(deadline) {
			return "stopping lfsvc timed out"
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func startService(name string) string {
	m, err := mgr.Connect()
	if err != nil {
		return err.Error()
	}
	defer m.Disconnect()
	s, err := m.OpenService(name)
	if err != nil {
		return "" // not installed: nothing to start
	}
	defer s.Close()
	if err := s.Start(); err != nil {
		return err.Error()
	}
	return ""
}
