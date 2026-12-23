#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <commdlg.h>
#include <shellapi.h>
#include <string>

#include "flutter_window.h"
#include "utils.h"

extern "C" __declspec(dllexport) intptr_t IlsLaunchNtfsReader(const wchar_t* arguments) {
  wchar_t executable[32768] = {};
  const DWORD length = GetModuleFileNameW(nullptr, executable, 32768);
  if (!length || length >= 32768) return 0;
  std::wstring helper(executable, length);
  const auto separator = helper.find_last_of(L'\\');
  if (separator == std::wstring::npos) return 0;
  helper.resize(separator + 1);
  helper += L"ils_ntfs_reader.exe";
  const auto com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  SHELLEXECUTEINFOW launch{};
  launch.cbSize = sizeof(launch);
  launch.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
  launch.lpVerb = L"runas";
  launch.lpFile = helper.c_str();
  launch.lpParameters = arguments;
  launch.nShow = SW_HIDE;
  const auto ok = ShellExecuteExW(&launch);
  if (SUCCEEDED(com)) CoUninitialize();
  return ok ? reinterpret_cast<intptr_t>(launch.hProcess) : 0;
}

extern "C" __declspec(dllexport) int IlsIndexService(int start) {
  const auto manager = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
  if (!manager) return -1;
  const auto service = OpenServiceW(manager, L"IntelligentLocalSearchIndex",
      SERVICE_QUERY_STATUS | (start ? SERVICE_START : 0));
  const auto error = GetLastError();
  CloseServiceHandle(manager);
  if (!service) return error == ERROR_SERVICE_DOES_NOT_EXIST ? -2 : -1;
  SERVICE_STATUS_PROCESS status{};
  DWORD size = 0;
  const auto known = QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO,
      reinterpret_cast<BYTE*>(&status), sizeof(status), &size);
  if (known && start && status.dwCurrentState == SERVICE_STOPPED &&
      !StartServiceW(service, 0, nullptr) && GetLastError() != ERROR_SERVICE_ALREADY_RUNNING) {
    CloseServiceHandle(service);
    return -1;
  }
  CloseServiceHandle(service);
  return known && status.dwCurrentState == SERVICE_RUNNING
      ? static_cast<int>(status.dwProcessId) : 0;
}

extern "C" __declspec(dllexport) int IlsSaveDiagnostics(wchar_t* path, DWORD units) {
  if (!path || units < 32) return 0;
  wcscpy_s(path, units, L"SearchDiagnostics.json");
  OPENFILENAMEW dialog{};
  dialog.lStructSize = sizeof(dialog);
  dialog.hwndOwner = GetActiveWindow();
  dialog.lpstrFile = path;
  dialog.nMaxFile = units;
  dialog.lpstrFilter = L"JSON report (*.json)\0*.json\0\0";
  dialog.lpstrDefExt = L"json";
  dialog.lpstrTitle = L"Save search diagnostics";
  dialog.Flags = OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR | OFN_EXPLORER;
  return GetSaveFileNameW(&dialog) ? 1 : 0;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Held until process exit so setup can ask users to close every window.
  CreateMutexW(nullptr, FALSE, L"Global\\Kaesar515.iSearch.Desktop");
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Intelligent Local Search", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
