//go:build !windows

// The non-Windows stubs of the location-trace mask: bpbcore is Windows-only in practice,
// but the package (and its tests) also compile on Linux in CI.
package main

// systemPrivacy is the privacyStatus's live snapshot; empty on other platforms.
func systemPrivacy() (map[string]any, map[string]any) {
	return map[string]any{"zone": "", "offset": 0}, map[string]any{"consent": "", "policy": false}
}

// maskTimezone is a no-op here: nothing to mask.
func maskTimezone(zone string) ([]byte, string) { return nil, "" }

// restoreTimezone is a no-op here.
func restoreTimezone(raw []byte) string { return "" }

// maskLocation is a no-op here.
func maskLocation() (*savedLocation, string) { return nil, "" }

// restoreLocation is a no-op here.
func restoreLocation(saved *savedLocation) string { return "" }
