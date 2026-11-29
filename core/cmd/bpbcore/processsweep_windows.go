//go:build windows

// The leftover-process sweep: a previous session's exit processes (and stale service
// instances) can survive their owner and hold the exit's ports (10828-10830), which fails
// the next connection with "listen 127.0.0.1:…: bind: Only one usage of each socket address".
// Only processes whose image lives in the app's own binary directory are touched — never a
// program the user runs from somewhere else.
package main

import (
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// exitBinaryNames are the exit processes (and Tor's pluggable transport).
var exitBinaryNames = []string{"psiphon.exe", "tor.exe", "lyrebird.exe"}

// killOrphanExits kills psiphon / tor / lyrebird processes started from our own binary
// directory that are still running (ExitProcess sweep, the Windows-only counterpart of the
// job objects). It runs before an exit starts and when the service starts.
func killOrphanExits(binDir string) {
	killProcessesUnder(binDir, exitBinaryNames, 0)
}

// killStaleCores kills other instances of this very binary: a stale service (hung or left
// over by an upgrade) blocks the local proxy ports and keeps old children. Never kills the
// calling process itself.
func killStaleCores(binDir string) {
	self, err := os.Executable()
	if err != nil {
		return
	}
	killProcessesUnder(binDir, []string{filepath.Base(self)}, os.Getpid())
}

// killProcessesUnder terminates the processes named in names (case-insensitive) whose image
// path is under binDir, except the PID in excludePid. It waits for each kill, so the ports
// are free by the time it returns.
func killProcessesUnder(binDir string, names []string, excludePid int) {
	if binDir == "" {
		return
	}
	match := make(map[string]bool, len(names))
	for _, name := range names {
		match[strings.ToLower(name)] = true
	}
	snapshot, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return
	}
	defer windows.CloseHandle(snapshot)

	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	if err := windows.Process32First(snapshot, &entry); err != nil {
		return
	}
	for {
		name := strings.ToLower(windows.UTF16ToString(entry.ExeFile[:]))
		if match[name] && int(entry.ProcessID) != excludePid {
			if image := processImage(entry.ProcessID); pathUnder(binDir, image) {
				terminateProcess(entry.ProcessID)
			}
		}
		if err := windows.Process32Next(snapshot, &entry); err != nil {
			break
		}
	}
}

// processImage is the executable's full path, or "" when it cannot be read.
func processImage(pid uint32) string {
	const processQueryLimitedInformation = 0x1000
	handle, err := windows.OpenProcess(processQueryLimitedInformation, false, pid)
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(handle)

	buf := make([]uint16, 1024)
	size := uint32(len(buf))
	query := windows.NewLazySystemDLL("kernel32.dll").NewProc("QueryFullProcessImageNameW")
	ret, _, _ := query.Call(
		uintptr(handle),
		0,
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(&size)),
	)
	if ret == 0 {
		return ""
	}
	return windows.UTF16ToString(buf[:size])
}

// pathUnder reports whether path is a file inside dir (or a subdirectory of it).
func pathUnder(dir, path string) bool {
	if dir == "" || path == "" {
		return false
	}
	dir = strings.ToLower(filepath.Clean(dir))
	path = strings.ToLower(filepath.Clean(path))
	if path == dir {
		return false
	}
	return strings.HasPrefix(path, dir+string(filepath.Separator))
}

// terminateProcess kills the process and waits until it is gone (the ports die with it).
func terminateProcess(pid uint32) {
	const processTerminate = 0x0001
	handle, err := windows.OpenProcess(processTerminate, false, pid)
	if err != nil {
		return
	}
	defer windows.CloseHandle(handle)
	if err := windows.TerminateProcess(handle, 1); err != nil {
		return
	}
	_, _ = windows.WaitForSingleObject(handle, 3000)
}
