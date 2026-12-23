// Called only by the final machine-wide uninstall. No profile path from the CLI.
#pragma once
#include <windows.h>
#include <shlobj.h>
#include <string>
#include <regex>
#include <vector>
#include <memory>

namespace cleanup {
struct Pin {
  HANDLE h;
  explicit Pin(HANDLE file) : h(file) {}
  ~Pin() { if (h != INVALID_HANDLE_VALUE) CloseHandle(h); }
  Pin(const Pin&) = delete;
  Pin& operator=(const Pin&) = delete;
};

inline bool Missing() {
  const DWORD e = GetLastError();
  return e == ERROR_PATH_NOT_FOUND || e == ERROR_FILE_NOT_FOUND;
}

inline bool DirectoryHandle(HANDLE h) {
  BY_HANDLE_FILE_INFORMATION info{};
  return GetFileInformationByHandle(h, &info) &&
      (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ==
          FILE_ATTRIBUTE_DIRECTORY;
}

inline bool Erase(HANDLE h) {
  FILE_DISPOSITION_INFO disposition{TRUE};
  return SetFileInformationByHandle(h, FileDispositionInfo, &disposition, sizeof(disposition)) != 0;
}

// Keep ancestors open without delete sharing. Never follow a junction, symlink
// or mount point, and delete through the same handle that passed validation.
inline bool Clean(const std::wstring& path) {
  if (path.size() < 4 || path.substr(1, 2) != L":\\" ||
      GetDriveTypeW(path.substr(0, 3).c_str()) != DRIVE_FIXED) return false;
  std::vector<std::unique_ptr<Pin>> pins;
  for (size_t pos = 3; ; ) {
    const auto end = path.find(L'\\', pos);
    const auto component = path.substr(pos, end - pos);
    if (component.empty() || component.back() == L'.' || component.back() == L' ' ||
        component.find_first_of(L":/*?") != std::wstring::npos) return false;
    auto pin = std::make_unique<Pin>(CreateFileW(path.substr(0,end).c_str(),
        FILE_READ_ATTRIBUTES | (end == std::wstring::npos ? DELETE : 0),
        FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (pin->h == INVALID_HANDLE_VALUE) return Missing();
    if (!DirectoryHandle(pin->h)) return false;
    pins.push_back(std::move(pin));
    if (end == std::wstring::npos) break;
    pos = end + 1;
  }
  std::vector<std::unique_ptr<Pin>> databases;
  for (const auto* name : {L"metadata.sqlite", L"content.sqlite"}) {
    const auto file = path + L"\\" + name;
    if (GetFileAttributesW((file+L"-journal").c_str()) != INVALID_FILE_ATTRIBUTES || !Missing())
      return false;
    auto pin = std::make_unique<Pin>(CreateFileW(file.c_str(), GENERIC_READ | DELETE,
        0, nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (pin->h == INVALID_HANDLE_VALUE) {
      if (Missing()) continue;
      return false;
    }
    BY_HANDLE_FILE_INFORMATION info{};
    if (!GetFileInformationByHandle(pin->h, &info) || info.nNumberOfLinks != 1 ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) return false;
    std::string header(4096, '\0');
    DWORD got = 0;
    if (!ReadFile(pin->h, header.data(), 4096, &got, nullptr) || got != 4096 ||
        header.compare(0, 16, "SQLite format 3\0", 16) != 0) return false;
    auto has = [&](const char* key) { return header.find(key) != std::string::npos; };
    if (name[0] == L'm' ? !(has("scope_entry") && has("file_entry") && has("journal_checkpoint"))
                       : !(has("content_preparation_event") && has("cuda_vector") && has("document_work")))
      return false;
    // A stopped WAL database can retain both sidecars. Require SQLite headers
    // and matching generation salts. Preserve unmatched or active files.
    std::string wal;
    for (auto suffix : {L"-wal", L"-shm"}) {
      auto side = std::make_unique<Pin>(CreateFileW((file + suffix).c_str(), GENERIC_READ | DELETE,
          0, nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
      if (side->h == INVALID_HANDLE_VALUE) {
        if (!Missing() || !wal.empty()) return false;
        continue;
      }
      if (header[18] != 2 || !GetFileInformationByHandle(side->h, &info) ||
          info.nNumberOfLinks != 1 || (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT))
        return false;
      std::string bytes(40, '\0');
      if (!ReadFile(side->h,bytes.data(),40,&got,nullptr) || got != 40) return false;
      if (suffix[1] == L'w') {
        if (bytes.compare(0,8,"\x37\x7f\x06\x82\x00\x2d\xe2\x18",8) != 0) return false;
        wal = bytes;
      } else if (wal.empty() || bytes.compare(0,4,"\x18\xe2\x2d\x00",4) != 0 ||
                 bytes.compare(32,8,wal,16,8) != 0) return false;
      databases.push_back(std::move(side));
    }
    databases.push_back(std::move(pin));
  }
  if (databases.empty()) return Erase(pins.back()->h);
  WIN32_FIND_DATAW entry{};
  HANDLE scan = FindFirstFileW((path + L"\\*").c_str(), &entry);
  if (scan == INVALID_HANDLE_VALUE) return false;
  const std::wregex descriptor(LR"(iSearch-MCP-[A-Za-z0-9_-]{16}\.json)");
  do {
    const std::wstring name(entry.cFileName);
    const bool ui = name == L"workspace.json";
    if (!ui && !std::regex_match(name, descriptor)) continue;
    Pin file(CreateFileW((path + L"\\" + name).c_str(), GENERIC_READ | DELETE, 0,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    BY_HANDLE_FILE_INFORMATION info{};
    if (!GetFileInformationByHandle(file.h, &info) || info.nNumberOfLinks != 1 ||
        info.nFileSizeHigh || info.nFileSizeLow > 512 ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) continue;
    std::string body(info.nFileSizeLow, '\0');
    DWORD count = 0;
    if (!ReadFile(file.h,body.data(),info.nFileSizeLow,&count,nullptr) || count != info.nFileSizeLow) continue;
    if (ui ? std::regex_match(body, std::regex(R"json(\{"mode":"(Smart search|Words|Filename)","view":"(List|Table|Grid)","preview":(true|false),"width":[0-9.]+,"order":"[a-zA-Z]+"\})json"))
           : std::regex_match(body, std::regex(R"json(\{"port":[0-9]{1,5},"token":"[A-Za-z0-9_-]{43}","comparisons":(true|false)\})json")))
      Erase(file.h);
  } while (FindNextFileW(scan, &entry));
  FindClose(scan);
  for (auto cache : {L"media-work", L"litert-lm-0.20.0-search-v1-768",
                     L"litert-lm-0.20.0-search-v1-768-gpu", L"media-embedding-440m-litert020-cpu",
                     L"media-embedding-440m-litert020-gpu", L"media-embedding-740m-litert020-audio-cpu"}) {
    Pin dir(CreateFileW((path + L"\\" + cache).c_str(), FILE_READ_ATTRIBUTES | DELETE,
        FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (!DirectoryHandle(dir.h)) continue;
    const auto folder = path + L"\\" + cache;
    HANDLE files = FindFirstFileW((folder + L"\\*").c_str(), &entry);
    if (files != INVALID_HANDLE_VALUE) {
      const std::wregex model(LR"(embeddinggemma-2-(text-270m|text-vision-440m|740m)\.litertlm_[0-9]+_[0-9]+\.[a-z_]+\.xnnpack_cache)");
      do {
        if (!std::regex_match(entry.cFileName, model)) continue;
        Pin f(CreateFileW((folder + L"\\" + entry.cFileName).c_str(), GENERIC_READ | DELETE,
            0, nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
        BY_HANDLE_FILE_INFORMATION info{};
        char magic[16]{};
        DWORD read = 0;
        if (GetFileInformationByHandle(f.h, &info) && info.nNumberOfLinks == 1 &&
            !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
            ReadFile(f.h, magic, 16, &read, nullptr) && read == 16 &&
            memcmp(magic+8, "XNNPACK", 8) == 0) Erase(f.h);
      } while (FindNextFileW(files, &entry));
      FindClose(files);
    }
    Erase(dir.h);
  }
  for (auto& db : databases) if (!Erase(db->h)) return false;
  databases.clear();
  return Erase(pins.back()->h);
}

inline bool Profiles() {
  PWSTR base = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_UserProfiles, 0, nullptr, &base))) return false;
  std::wstring root(base);
  CoTaskMemFree(base);
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_LOCAL_MACHINE,
      L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\ProfileList", 0,
      KEY_READ | KEY_WOW64_64KEY, &key) != ERROR_SUCCESS) return false;
  bool ok = true;
  for (DWORD i = 0; ; ++i) {
    wchar_t sid[256]{}, user[MAX_PATH]{};
    DWORD n = 256, bytes = sizeof(user);
    const auto status = RegEnumKeyExW(key,i,sid,&n,nullptr,nullptr,nullptr,nullptr);
    if (status == ERROR_NO_MORE_ITEMS) break;
    if (status != ERROR_SUCCESS) { ok = false; break; }
    if (wcsncmp(sid,L"S-1-5-21-",9) && wcsncmp(sid,L"S-1-12-1-",9)) continue;
    if (RegGetValueW(key,sid,L"ProfileImagePath",RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ,
                     nullptr,user,&bytes) != ERROR_SUCCESS) { ok = false; continue; }
    const std::wstring path(user);
    if (path.find_last_of(L'\\') != root.size() ||
        _wcsnicmp(user,root.c_str(),root.size()) != 0 ||
        !Clean(path + L"\\AppData\\Local\\IntelligentLocalSearch")) ok = false;
  }
  RegCloseKey(key);
  return ok;
}
}  // namespace cleanup
