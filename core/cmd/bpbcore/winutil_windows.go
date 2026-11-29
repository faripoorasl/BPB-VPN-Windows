//go:build windows

// Windows helpers: elevation, the wintun driver and opening URLs.
package main

import (
	"os"
	"path/filepath"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// isElevated: the process's token has administrator rights.
func isElevated() bool {
	return windows.GetCurrentProcessToken().IsElevated()
}

// wintunFound: the TUN driver is next to the binary or in the system dir.
func wintunFound(binDir string) bool {
	if _, err := os.Stat(filepath.Join(binDir, "wintun.dll")); err == nil {
		return true
	}
	sysDir := os.Getenv("SystemRoot")
	if sysDir == "" {
		sysDir = `C:\Windows`
	}
	if _, err := os.Stat(filepath.Join(sysDir, "System32", "wintun.dll")); err == nil {
		return true
	}
	return false
}

// openURL opens [url] in the default browser; false if nothing could handle it.
func openURL(url string) bool {
	if url == "" {
		return false
	}
	// ShellExecute "open" without spawning a console window.
	urlUTF16, err := syscall.UTF16PtrFromString(url)
	if err != nil {
		return false
	}
	shell32 := windows.NewLazySystemDLL("shell32.dll")
	shellExecute := shell32.NewProc("ShellExecuteW")
	ret, _, _ := shellExecute.Call(0, 0, uintptr(unsafe.Pointer(urlUTF16)), 0, 0, 1 /* SW_SHOWNORMAL */)
	return ret > 32
}

// attachExitJob puts the exit process into a kill-on-close job object: when this service
// dies for any reason (a crash, Task Manager, an upgrade), the exit — and Tor's lyrebird —
// are killed by the kernel instead of lingering with the exit's ports bound. Best effort: on
// failure the sweep still cleans the leftovers up at the next start.
func attachExitJob(p *exitProcess) {
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		return
	}
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return
	}
	var info windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info))); err != nil {
		windows.CloseHandle(job)
		return
	}
	proc, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE,
		false, uint32(p.cmd.Process.Pid))
	if err != nil {
		windows.CloseHandle(job)
		return
	}
	defer windows.CloseHandle(proc)
	if err := windows.AssignProcessToJobObject(job, proc); err != nil {
		windows.CloseHandle(job)
		return
	}
	p.mu.Lock()
	if p.job != 0 {
		p.mu.Unlock()
		windows.CloseHandle(job)
		return
	}
	p.job = uintptr(job)
	p.mu.Unlock()
}

// releaseExitJob closes the exit's job handle: the process is already gone (it runs when the
// process exited), so the kill-on-close limit has nothing left to kill. Idempotent.
func releaseExitJob(p *exitProcess) {
	p.mu.Lock()
	job := p.job
	p.job = 0
	p.mu.Unlock()
	if job != 0 {
		windows.CloseHandle(windows.Handle(job))
	}
}
