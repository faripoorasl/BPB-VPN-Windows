#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

// The app's fixed window size, the same on every machine (the layout mirrors the phone UI).
static const wchar_t kWindowTitle[] = L"BPB VPN";
static const int kWindowWidth = 420;
static const int kWindowHeight = 840;

// All the app's child processes (the BPB core service and the tunnel cores it spawns)
// die with the app, even on a hard exit: the job's kill-on-close flag ends them when
// the runner's process goes away. The handle is intentionally never closed.
void EnterKillChildrenJob() {
  HANDLE job = ::CreateJobObjectW(nullptr, nullptr);
  if (!job) {
    return;
  }
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (::SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits,
                                sizeof(limits))) {
    ::AssignProcessToJobObject(job, ::GetCurrentProcess());
  }
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // One window at a time: a second launch focuses the running one.
  ::CreateMutexW(nullptr, TRUE, L"BPB_VPN_SingleInstance");
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(nullptr, kWindowTitle);
    if (existing) {
      ::ShowWindow(existing, SW_RESTORE);
      ::SetForegroundWindow(existing);
    }
    return EXIT_SUCCESS;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // Auto-start launches with --background: the window stays hidden in the tray and
  // nothing connects (the app never auto-connects).
  bool start_hidden = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--background") {
      start_hidden = true;
    }
  }

  EnterKillChildrenJob();

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  window.SetStartHidden(start_hidden);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(kWindowWidth, kWindowHeight);
  if (!window.Create(kWindowTitle, origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  // The window keeps its size: no resize grips, no maximize.
  window.SetFixedSize(true);
  // The tray icon next to the clock: open / exit while the window is hidden.
  window.EnableTrayIcon();

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
