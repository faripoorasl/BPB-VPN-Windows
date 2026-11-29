//go:build !windows

// Non-Windows stubs, so the host builds (and the integration tests run) on other platforms.
package main

// killOrphanExits is the Windows sweep's stub: nothing to clean up here (the exits die with
// the service through the closed stdin).
func killOrphanExits(binDir string) {}

// killStaleCores is the Windows sweep's stub.
func killStaleCores(binDir string) {}
