#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <sddl.h>
#include <winioctl.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <cwctype>
#include <cwchar>
#include <iterator>
#include <string>
#include <string_view>
#include <sstream>
#include <unordered_map>
#include <vector>
#include "profile_cleanup.h"

namespace {

HANDLE stop_event = nullptr;

bool ServiceStopping() {
  return stop_event && WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0;
}

struct Handle {
  explicit Handle(HANDLE value = INVALID_HANDLE_VALUE) : value(value) {}
  ~Handle() { if (valid()) CloseHandle(value); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  bool valid() const { return value && value != INVALID_HANDLE_VALUE; }
  HANDLE value;
};

struct Node {
  uint64_t id;
  std::wstring name;
  bool directory;
};
using Tree = std::unordered_multimap<uint64_t, Node>;

std::vector<BYTE> TokenData(HANDLE token, TOKEN_INFORMATION_CLASS type) {
  DWORD bytes = 0;
  GetTokenInformation(token, type, nullptr, 0, &bytes);
  std::vector<BYTE> data(bytes);
  if (!bytes || !GetTokenInformation(token, type, data.data(), bytes, &bytes))
    data.clear();
  return data;
}

bool TrustedClient(HANDLE pipe, HANDLE owner, DWORD expected) {
  ULONG pid = 0;
  if (!GetNamedPipeClientProcessId(pipe, &pid) || pid != expected) return false;
  DWORD client_session = 0, own_session = 0;
  if (!ProcessIdToSessionId(pid, &client_session) ||
      !ProcessIdToSessionId(GetCurrentProcessId(), &own_session) ||
      own_session != client_session) return false;
  if (!ImpersonateNamedPipeClient(pipe)) return false;
  Handle client;
  const bool opened = OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, TRUE, &client.value);
  const auto elevation = opened ? TokenData(client.value, TokenElevation) : std::vector<BYTE>{};
  const auto client_user = opened ? TokenData(client.value, TokenUser) : std::vector<BYTE>{};
  const auto owner_user = TokenData(owner, TokenUser);
  if (!RevertToSelf()) ExitProcess(1);
  return !elevation.empty() && !client_user.empty() && !owner_user.empty() &&
         !reinterpret_cast<const TOKEN_ELEVATION*>(elevation.data())->TokenIsElevated &&
         EqualSid(reinterpret_cast<const TOKEN_USER*>(client_user.data())->User.Sid,
                  reinterpret_cast<const TOKEN_USER*>(owner_user.data())->User.Sid);
}

std::wstring Decode(std::wstring_view encoded) {
  if (encoded.empty() || encoded.size() > 4096 || encoded.size() % 4) return {};
  std::wstring result;
  for (size_t i = 0; i < encoded.size(); i += 4) {
    unsigned value = 0;
    for (size_t j = i; j < i + 4; ++j) {
      const auto c = encoded[j];
      if (c >= L'0' && c <= L'9') value = value * 16 + (c - L'0');
      else if (c >= L'a' && c <= L'f') value = value * 16 + (c - L'a' + 10);
      else return {};
    }
    if (!value) return {};
    result.push_back(static_cast<wchar_t>(value));
  }
  return result;
}

bool EligibleName(const std::wstring& name) {
  if (name.empty() || name.back() == L'.' || name.back() == L' ' ||
      std::any_of(name.begin(), name.end(), [](wchar_t c) {
        return c < 32 || c == L'\\' || c == L'/' || c == L':' || c == L'<'
            || c == L'>' || c == L'"' || c == L'|' || c == L'?' || c == L'*';
      })) return false;
  constexpr std::wstring_view blocked[] = {
      L"system volume information", L"$recycle.bin", L".ssh",
      L".gnupg", L".aws", L".azure", L".git", L".codex", L".env", L".npmrc",
      L".netrc", L"id_rsa", L"id_ed25519", L"id_ecdsa", L"pagefile.sys",
      L"hiberfil.sys", L"swapfile.sys",
  };
  std::wstring folded = name;
  for (auto& c : folded) c = static_cast<wchar_t>(std::towlower(c));
  return folded.rfind(L".env.", 0) != 0 &&
      std::find(std::begin(blocked), std::end(blocked), folded) == std::end(blocked);
}

bool CoverageAddedName(const std::wstring& name) {
  for (const auto* previous : {L"windows", L"program files", L"program files (x86)",
                               L"programdata", L"appdata"}) {
    if (_wcsicmp(name.c_str(), previous) == 0) return true;
  }
  return false;
}

bool Under(const std::wstring& parent, const std::wstring& path) {
  return path == parent || (path.size() > parent.size() &&
      path.compare(0, parent.size(), parent) == 0 &&
      (parent.back() == L'\\' || path[parent.size()] == L'\\'));
}

bool VolumeMatches(const std::wstring& drive, const std::wstring& expected) {
  wchar_t name[64] = {}, format[16] = {};
  return GetVolumeNameForVolumeMountPointW(drive.c_str(), name, 64) &&
      expected == name &&
      GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
                            nullptr, format, 16) &&
      std::wstring_view(format) == L"NTFS";
}

bool Info(const std::wstring& path, bool hidden, BY_HANDLE_FILE_INFORMATION& info,
          DWORD access = GENERIC_READ) {
  constexpr DWORD excluded = FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_REPARSE_POINT |
      FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS;
  if (path.size() > 1024) return false;
  const auto extended = L"\\\\?\\" + path;
  Handle file(CreateFileW(extended.c_str(), access,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT |
                         FILE_FLAG_OPEN_NO_RECALL, nullptr));
  // Windows can mark the volume mount root itself hidden and system. Its
  // canonical path and access still have to pass before we inspect children.
  const bool drive_root = path.size() == 3 && path[1] == L':' && path[2] == L'\\';
  const DWORD ignored = drive_root ? FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM : 0;
  const DWORD denied = (excluded | (hidden ? 0u : FILE_ATTRIBUTE_HIDDEN)) & ~ignored;
  if (!file.valid() || !GetFileInformationByHandle(file.value, &info) ||
      (info.dwFileAttributes & denied)) return false;
  wchar_t resolved[1030] = {};
  const DWORD length = GetFinalPathNameByHandleW(file.value, resolved,
      static_cast<DWORD>(std::size(resolved)), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
  return length && length < std::size(resolved) && extended == resolved;
}

uint64_t Reference(const BY_HANDLE_FILE_INFORMATION& info) {
  return (static_cast<uint64_t>(info.nFileIndexHigh) << 32) | info.nFileIndexLow;
}

bool RootInfo(const std::wstring& root, bool hidden, BY_HANDLE_FILE_INFORMATION& info) {
  // Verify every ancestor under the ordinary token. Opening a descendant can
  // otherwise traverse a reparse point or a directory the caller cannot list.
  size_t end = 3;
  while (end <= root.size()) {
    if (!Info(root.substr(0, end), hidden, info) ||
        !(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) return false;
    if (end == root.size()) return true;
    const auto separator = root.find(L'\\', end + 1);
    end = separator == std::wstring::npos ? root.size() : separator;
  }
  return false;
}

bool ReadTree(HANDLE volume, Tree& tree, ULONGLONG deadline, HANDLE pipe = nullptr) {
  MFT_ENUM_DATA_V0 input{};
  input.HighUsn = MAXLONGLONG;
  std::vector<BYTE> buffer(256 * 1024);
  while (!ServiceStopping() && GetTickCount64() < deadline) {
    if (pipe && !PeekNamedPipe(pipe, nullptr, 0, nullptr, nullptr, nullptr)) return false;
    DWORD read = 0;
    if (!DeviceIoControl(volume, FSCTL_ENUM_USN_DATA, &input, sizeof(input),
                         buffer.data(), static_cast<DWORD>(buffer.size()), &read, nullptr))
      return GetLastError() == ERROR_HANDLE_EOF;
    if (read < sizeof(uint64_t)) return false;
    uint64_t cursor;
    std::memcpy(&cursor, buffer.data(), sizeof(cursor));
    if (cursor <= input.StartFileReferenceNumber) return false;
    for (size_t offset = sizeof(cursor); offset < read;) {
      constexpr auto header = offsetof(USN_RECORD_V2, FileName);
      if (read - offset < header) return false;
      const auto* record = reinterpret_cast<const USN_RECORD_V2*>(buffer.data() + offset);
      const auto length = record->RecordLength;
      if (record->MajorVersion != 2 || length < header || length % 8 ||
          length > read - offset || record->FileNameOffset < header ||
          record->FileNameOffset > length ||
          record->FileNameLength % sizeof(wchar_t) ||
          record->FileNameOffset % sizeof(wchar_t) ||
          record->FileNameLength > length - record->FileNameOffset) return false;
      const auto* name = reinterpret_cast<const wchar_t*>(buffer.data() + offset + record->FileNameOffset);
      if (tree.size() >= 4000000) return false;
      tree.emplace(record->ParentFileReferenceNumber,
                   Node{record->FileReferenceNumber, std::wstring(name, record->FileNameLength / sizeof(wchar_t)),
                        (record->FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0});
      offset += length;
    }
    input.StartFileReferenceNumber = cursor;
  }
  return false;
}

template <typename T>
void Append(std::vector<BYTE>& buffer, const T& value) {
  const auto* bytes = reinterpret_cast<const BYTE*>(&value);
  buffer.insert(buffer.end(), bytes, bytes + sizeof(value));
}

bool Send(HANDLE pipe, std::vector<BYTE>& buffer, ULONGLONG deadline) {
  DWORD offset = 0;
  const auto total = static_cast<DWORD>(buffer.size());
  while (!ServiceStopping() && offset < total && GetTickCount64() < deadline) {
    DWORD written = 0;
    if (!WriteFile(pipe, buffer.data() + offset, total - offset, &written, nullptr))
      return false;
    offset += written;
    if (!written) Sleep(10);
  }
  if (offset != total) return false;
  buffer.clear();
  return true;
}

void AddEntry(std::vector<BYTE>& buffer, const std::wstring& path,
              const BY_HANDLE_FILE_INFORMATION& info, uint64_t folder_hints = 0) {
  const uint32_t units = static_cast<uint32_t>(path.size());
  const uint32_t directory = (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
  const auto filetime = (static_cast<uint64_t>(info.ftLastWriteTime.dwHighDateTime) << 32) |
                        info.ftLastWriteTime.dwLowDateTime;
  const auto modified = (static_cast<int64_t>(filetime) - 116444736000000000LL) / 10000;
  // Incremental folder records carry refresh flags in the size field.
  const auto bytes = directory ? folder_hints :
      (static_cast<uint64_t>(info.nFileSizeHigh) << 32) | info.nFileSizeLow;
  Append(buffer, units);
  Append(buffer, directory);
  Append(buffer, modified);
  Append(buffer, bytes);
  const auto* name = reinterpret_cast<const BYTE*>(path.data());
  buffer.insert(buffer.end(), name, name + path.size() * sizeof(wchar_t));
}

bool Publish(HANDLE pipe, const std::wstring& root, bool hidden,
             const std::vector<std::wstring>& exclusions, const Tree& tree,
             ULONGLONG deadline, bool filenames_only = false,
             bool coverage_expansion = false) {
  BY_HANDLE_FILE_INFORMATION root_info{};
  if (!RootInfo(root, hidden, root_info)) return false;
  struct PendingDirectory {
    std::wstring path;
    uint64_t id;
    bool publish;
  };
  std::vector<PendingDirectory> pending{{root, Reference(root_info), !coverage_expansion}};
  std::vector<BYTE> buffer;
  unsigned visited = 0;
  auto last_flush = GetTickCount64();
  if (root.size() > 3 && !coverage_expansion) AddEntry(buffer, root, root_info);
  while (!ServiceStopping() && !pending.empty() && GetTickCount64() < deadline) {
    auto directory = std::move(pending.back());
    pending.pop_back();
    const auto [first, last] = tree.equal_range(directory.id);
    for (auto item = first; item != last; ++item) {
      if (++visited % 256 == 0) {
        const auto now = GetTickCount64();
        if (now >= deadline || ServiceStopping() ||
            !PeekNamedPipe(pipe, nullptr, 0, nullptr, nullptr, nullptr)) return false;
        if (!buffer.empty() && now - last_flush >= 1000) {
          if (!Send(pipe, buffer, deadline)) return false;
          last_flush = GetTickCount64();
        }
      }
      const auto& node = item->second;
      const bool publish = directory.publish || CoverageAddedName(node.name);
      if ((!publish && !node.directory) || !EligibleName(node.name) ||
          node.id == directory.id) continue;
      auto path = directory.path;
      if (path.back() != L'\\') path += L'\\';
      path += node.name;
      if (std::any_of(exclusions.begin(), exclusions.end(),
                      [&](const auto& excluded) { return Under(excluded, path); })) continue;
      if (!publish) {
        // Walk to candidate branches using the MFT without reopening old files.
        if (path.size() <= 1024) pending.push_back({std::move(path), node.id, false});
        continue;
      }
      if (!directory.publish) {
        BY_HANDLE_FILE_INFORMATION parent{};
        if (!RootInfo(directory.path, hidden, parent) || Reference(parent) != directory.id ||
            parent.dwVolumeSerialNumber != root_info.dwVolumeSerialNumber) continue;
      }
      BY_HANDLE_FILE_INFORMATION info{};
      const DWORD access = filenames_only && !node.directory ? FILE_READ_ATTRIBUTES : GENERIC_READ;
      if (!Info(path, hidden, info, access) ||
          ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != node.directory ||
          info.dwVolumeSerialNumber != root_info.dwVolumeSerialNumber ||
          Reference(info) != node.id) continue;
      AddEntry(buffer, path, info);
      if (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        pending.push_back({std::move(path), node.id, true});
      if (buffer.size() >= 48 * 1024) {
        if (!Send(pipe, buffer, deadline)) return false;
        last_flush = GetTickCount64();
      }
    }
  }
  if (!pending.empty()) return false;
  Append(buffer, uint32_t{0});
  return Send(pipe, buffer, deadline);
}

int RunNtfsReader(int argc, wchar_t** argv) {
  if (argc < 7 || argc > 39 || std::wstring_view(argv[1]) != L"--ntfs-reader") return 1;
  const std::wstring token = argv[2];
  if (token.size() != 32 || token.find_first_not_of(L"0123456789abcdef") != std::wstring::npos)
    return 1;
  wchar_t* end = nullptr;
  const DWORD pid = std::wcstoul(argv[3], &end, 10);
  const bool hidden = std::wstring_view(argv[4]) == L"1";
  const auto root = Decode(argv[5]);
  const auto volume_name = Decode(argv[6]);
  if (!pid || !end || *end || root.size() < 3 || root[0] < L'A' || root[0] > L'Z' ||
      root[1] != L':' || root[2] != L'\\' || root.find(L'/', 3) != std::wstring::npos ||
      root.find(L':', 2) != std::wstring::npos) return 1;
  for (size_t start = 3; start < root.size();) {
    const auto next = root.find(L'\\', start);
    if (!EligibleName(root.substr(start, next == std::wstring::npos ? next : next - start))) return 1;
    if (next == std::wstring::npos) break;
    start = next + 1;
  }
  std::vector<std::wstring> exclusions;
  for (int i = 7; i < argc; ++i) {
    auto excluded = Decode(argv[i]);
    if (excluded.empty() || Under(excluded, root)) return 1;
    if (Under(root, excluded)) exclusions.push_back(std::move(excluded));
  }

  Handle owner;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &owner.value)) return 1;
  const auto user = TokenData(owner.value, TokenUser);
  if (user.empty()) return 1;
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(reinterpret_cast<const TOKEN_USER*>(user.data())->User.Sid, &sid))
    return 1;
  const auto sddl = std::wstring(L"D:P(A;;GRGW;;;") + sid + L")S:(ML;;NW;;;ME)";
  LocalFree(sid);
  PSECURITY_DESCRIPTOR security = nullptr;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          sddl.c_str(), SDDL_REVISION_1, &security, nullptr)) return 1;
  SECURITY_ATTRIBUTES sa{sizeof(sa), security, FALSE};
  const auto pipe_name = L"\\\\.\\pipe\\IntelligentLocalSearch-" + token;
  Handle pipe(CreateNamedPipeW(pipe_name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
      PIPE_TYPE_BYTE | PIPE_NOWAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 64 * 1024, 1024, 0, &sa));
  LocalFree(security);
  if (!pipe.valid()) return 1;
  const auto connect_deadline = GetTickCount64() + 15000;
  while (!ConnectNamedPipe(pipe.value, nullptr)) {
    const auto error = GetLastError();
    if (error == ERROR_PIPE_CONNECTED) break;
    if (error != ERROR_PIPE_LISTENING || GetTickCount64() >= connect_deadline) return 1;
    Sleep(15);
  }
  BYTE ready = 0;
  DWORD read = 0;
  while (true) {
    if (ReadFile(pipe.value, &ready, 1, &read, nullptr) && read == 1) break;
    const auto error = GetLastError();
    if ((error != ERROR_NO_DATA && error != ERROR_PIPE_LISTENING) ||
        GetTickCount64() >= connect_deadline) return 1;
    Sleep(15);
  }
  if (read != 1 || ready != 1 || !TrustedClient(pipe.value, owner.value, pid)) return 1;
  SetPriorityClass(GetCurrentProcess(), BELOW_NORMAL_PRIORITY_CLASS);
  const auto deadline = GetTickCount64() + 90000;
  const auto drive = root.substr(0, 3);
  if (!VolumeMatches(drive, volume_name)) return 1;
  // Open the already verified volume GUID. A drive-letter replacement cannot
  // redirect this handle to a different device.
  Handle volume(CreateFileW(volume_name.substr(0, volume_name.size() - 1).c_str(),
      GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      nullptr, OPEN_EXISTING, 0, nullptr));
  if (!volume.valid()) return 1;
  Tree tree;
  if (!ReadTree(volume.value, tree, deadline) || !ImpersonateNamedPipeClient(pipe.value)) return 1;
  const bool ok = VolumeMatches(drive, volume_name) &&
      Publish(pipe.value, root, hidden, exclusions, tree, deadline);
  if (!RevertToSelf()) ExitProcess(1);
  if (ok) {
    const auto ack_deadline = GetTickCount64() + 2000;
    do {
      if (ReadFile(pipe.value, &ready, 1, &read, nullptr)) break;
      if (GetLastError() != ERROR_NO_DATA) break;
      Sleep(10);
    } while (GetTickCount64() < ack_deadline);
  }
  return ok ? 0 : 1;
}

constexpr wchar_t kService[] = L"IntelligentLocalSearchIndex";
constexpr wchar_t kPipe[] = LR"(\\.\pipe\IntelligentLocalSearch.Index.v1)";
SERVICE_STATUS_HANDLE service_status = nullptr;

bool ReadRequest(HANDLE pipe, std::wstring& request) {
  const auto deadline = GetTickCount64() + 3000;
  bool done = false;
  while (!ServiceStopping() && !done && GetTickCount64() < deadline) {
    char buffer[4096];
    DWORD read = 0;
    if (!ReadFile(pipe, buffer, sizeof(buffer), &read, nullptr)) {
      if (GetLastError() != ERROR_NO_DATA) return false;
    }
    for (DWORD i = 0; i < read; ++i) {
      if (buffer[i] == '\n') {
        done = true;
        break;
      }
      if (buffer[i] < ' ' || buffer[i] > '~' || request.size() >= 32760)
        return false;
      request += static_cast<wchar_t>(buffer[i]);
    }
    if (!done && !read) Sleep(10);
  }
  return done;
}

bool EnterClient(HANDLE pipe) {
  ULONG pid = 0;
  DWORD process_session = 0, bytes = 0, token_session = 0;
  TOKEN_ELEVATION elevation{};
  SECURITY_IMPERSONATION_LEVEL level{};
  if (!GetNamedPipeClientProcessId(pipe, &pid) ||
      !ProcessIdToSessionId(pid, &process_session) || !process_session ||
      !ImpersonateNamedPipeClient(pipe)) return false;
  Handle token;
  const bool valid =
      OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, TRUE, &token.value) &&
      GetTokenInformation(token.value, TokenSessionId, &token_session,
                          sizeof(token_session), &bytes) &&
      token_session == process_session &&
      GetTokenInformation(token.value, TokenElevation, &elevation,
                          sizeof(elevation), &bytes) && !elevation.TokenIsElevated &&
      GetTokenInformation(token.value, TokenImpersonationLevel, &level,
                          sizeof(level), &bytes) && level == SecurityImpersonation;
  if (!valid && !RevertToSelf()) ExitProcess(1);
  return valid;
}

bool LocalPath(const std::wstring& path) {
  if (path.size() < 3 || path[0] < L'A' || path[0] > L'Z' ||
      path[1] != L':' || path[2] != L'\\') return false;
  for (size_t start = 3; start < path.size();) {
    const auto separator = path.find(L'\\', start);
    if (!EligibleName(path.substr(start, separator == std::wstring::npos
                                            ? separator : separator - start))) return false;
    if (separator == std::wstring::npos) return true;
    start = separator + 1;
  }
  return path.size() == 3;
}

struct ChangedFolder {
  BY_HANDLE_FILE_INFORMATION info;
  uint64_t hints = 0;
};

using ChangedFolders = std::unordered_map<std::wstring, ChangedFolder>;

constexpr DWORD kTopologyReasons =
    USN_REASON_FILE_CREATE | USN_REASON_FILE_DELETE |
    USN_REASON_RENAME_OLD_NAME | USN_REASON_RENAME_NEW_NAME;
constexpr DWORD kDirectoryPolicyReasons =
    USN_REASON_SECURITY_CHANGE | USN_REASON_REPARSE_POINT_CHANGE;
constexpr DWORD kIndexReasons = kTopologyReasons |
    kDirectoryPolicyReasons | USN_REASON_BASIC_INFO_CHANGE |
    USN_REASON_DATA_OVERWRITE | USN_REASON_DATA_EXTEND | USN_REASON_DATA_TRUNCATION |
    USN_REASON_HARD_LINK_CHANGE;

enum class SnapshotCause : uint32_t {
  none,
  no_checkpoint,
  journal_unavailable,
  journal_replaced,
  root_changed,
  cursor_unavailable,
  journal_read_failed,
  journal_record_invalid,
  directory_policy_changed,
  filename_coverage_expanded,
};

struct JournalReplay {
  USN cursor;
  SnapshotCause cause = SnapshotCause::none;
};

constexpr int kPolicyRefreshProtocol = 5;
constexpr uint64_t kRefreshSubtree = 1;
constexpr uint64_t kSecurityRefresh = 2;
constexpr uint64_t kReparseRefresh = 4;

uint64_t DirectoryPolicyHints(DWORD attributes, DWORD reasons) {
  if (!(attributes & FILE_ATTRIBUTE_DIRECTORY)) return 0;
  return ((reasons & USN_REASON_SECURITY_CHANGE) ? kSecurityRefresh : 0) |
         ((reasons & USN_REASON_REPARSE_POINT_CHANGE) ? kReparseRefresh : 0);
}

bool JournalBatchFull(unsigned records, size_t folders) {
  return records >= 4096 || folders >= 127;  // A record can add two folders.
}

void QueueFolder(ChangedFolders& folders, const std::wstring& path,
                 const BY_HANDLE_FILE_INFORMATION& info, uint64_t hints) {
  auto& folder = folders.try_emplace(path, ChangedFolder{info}).first->second;
  folder.hints |= hints;
}

bool QueueScopePolicyChange(const std::wstring& root, uint64_t root_id, bool hidden,
                            int protocol, uint64_t policy, ChangedFolders& folders) {
  if (protocol < kPolicyRefreshProtocol) return true;
  BY_HANDLE_FILE_INFORMATION info{};
  if (RootInfo(root, hidden, info) && Reference(info) == root_id)
    QueueFolder(folders, root, info, kRefreshSubtree | policy);
  return false;
}

bool QueueChildChange(const std::wstring& parent, const std::wstring& path, bool hidden,
                      int protocol, DWORD attributes, DWORD reasons,
                      const std::vector<std::wstring>& exclusions, ChangedFolders& folders) {
  if (std::any_of(exclusions.begin(), exclusions.end(),
                  [&](const auto& excluded) { return Under(excluded, path); })) return false;
  const auto policy = DirectoryPolicyHints(attributes, reasons);
  if (policy && protocol < kPolicyRefreshProtocol) return true;
  BY_HANDLE_FILE_INFORMATION info{};
  const auto previous = folders.find(parent);
  if (previous != folders.end()) info = previous->second.info;
  else if (!RootInfo(parent, hidden, info)) return false;
  QueueFolder(folders, parent, info, 0);
  if ((attributes & FILE_ATTRIBUTE_DIRECTORY) && (policy || (reasons & kTopologyReasons))) {
    if (RootInfo(path, hidden, info)) {
      // Recheck the branch even when this name already existed in the index.
      QueueFolder(folders, path, info, kRefreshSubtree | policy);
    } else if (policy) {
      // The visible parent reconciles its children without exposing the blocked path.
      folders.at(parent).hints |= policy;
    }
  }
  return false;
}

bool ScopeChange(HANDLE hint, const std::wstring& root, uint64_t root_id,
                 bool hidden, int protocol,
                 const std::vector<std::wstring>& exclusions,
                 const USN_RECORD_V2& record, ChangedFolders& folders) {
  if (!(record.Reason & kIndexReasons)) return false;
  const auto policy = DirectoryPolicyHints(record.FileAttributes, record.Reason);
  if (policy && record.FileReferenceNumber == root_id)
    return QueueScopePolicyChange(root, root_id, hidden, protocol, policy, folders);
  const auto* name = reinterpret_cast<const wchar_t*>(
      reinterpret_cast<const BYTE*>(&record) + record.FileNameOffset);
  const std::wstring leaf(name, record.FileNameLength / sizeof(wchar_t));
  if (!EligibleName(leaf)) return false;
  FILE_ID_DESCRIPTOR id{};
  id.dwSize = sizeof(id);
  id.Type = FileIdType;
  id.FileId.QuadPart = static_cast<LONGLONG>(record.ParentFileReferenceNumber);
  Handle directory(OpenFileById(hint, &id, FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT));
  if (!directory.valid()) {
    // Removed directories also produce records against their own live parent.
    return false;
  }
  wchar_t resolved[1030] = {};
  const auto units = GetFinalPathNameByHandleW(directory.value, resolved,
      static_cast<DWORD>(std::size(resolved)), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
  if (units < 7 || units >= std::size(resolved) ||
      std::wstring_view(resolved, 4) != L"\\\\?\\") return false;
  std::wstring parent(resolved + 4, units - 4);
  if (!LocalPath(parent)) return false;
  auto path = parent;
  if (path.back() != L'\\') path += L'\\';
  path += leaf;
  if (!Under(root, parent)) {
    return policy && Under(path, root) &&
        QueueScopePolicyChange(root, root_id, hidden, protocol, policy, folders);
  }
  return QueueChildChange(parent, path, hidden, protocol, record.FileAttributes,
                          record.Reason, exclusions, folders);
}

JournalReplay ReadJournalChanges(
    HANDLE pipe, HANDLE volume, const std::wstring& root, uint64_t root_id,
    bool hidden, int protocol,
    const std::vector<std::wstring>& exclusions, USN_JOURNAL_DATA_V0 journal,
    USN previous, ULONGLONG deadline, ChangedFolders& folders) {
  READ_USN_JOURNAL_DATA_V0 input{};
  input.StartUsn = previous;
  input.UsnJournalID = journal.UsnJournalID;
  input.ReasonMask = kIndexReasons;
  std::vector<BYTE> buffer(128 * 1024);
  unsigned records = 0;
  while (input.StartUsn < journal.NextUsn && GetTickCount64() < deadline) {
    DWORD read = 0;
    if (!DeviceIoControl(volume, FSCTL_READ_USN_JOURNAL, &input, sizeof(input),
                         buffer.data(), static_cast<DWORD>(buffer.size()), &read, nullptr) ||
        read < sizeof(USN)) return {previous, SnapshotCause::journal_read_failed};
    USN next = 0;
    std::memcpy(&next, buffer.data(), sizeof(next));
    if (next <= input.StartUsn || !EnterClient(pipe))
      return {previous, SnapshotCause::journal_read_failed};
    JournalReplay result{std::min(next, journal.NextUsn)};
    Handle hint(CreateFileW((L"\\\\?\\" + root.substr(0, 3)).c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr));
    if (!hint.valid()) result.cause = SnapshotCause::journal_read_failed;
    for (size_t offset = sizeof(next);
         offset < read && result.cause == SnapshotCause::none;) {
      const auto* record = reinterpret_cast<const USN_RECORD_V2*>(buffer.data() + offset);
      constexpr auto header = offsetof(USN_RECORD_V2, FileName);
      if (read - offset < header || record->MajorVersion != 2 ||
          record->RecordLength < header || record->RecordLength % 8 ||
          record->RecordLength > read - offset || record->FileNameOffset < header ||
          record->FileNameOffset % sizeof(wchar_t) ||
          record->FileNameOffset > record->RecordLength ||
          record->FileNameLength % sizeof(wchar_t) ||
          record->FileNameLength > record->RecordLength - record->FileNameOffset ||
          record->Usn < input.StartUsn || record->Usn >= next) {
        result.cause = SnapshotCause::journal_record_invalid;
        break;
      }
      if (record->Usn >= journal.NextUsn) break;
      if (JournalBatchFull(records, folders.size()) || GetTickCount64() >= deadline) {
        // The next request resumes at this unprocessed journal record.
        result.cursor = record->Usn;
        break;
      }
      ++records;
      if (ScopeChange(hint.value, root, root_id, hidden, protocol, exclusions,
                      *record, folders)) {
        result.cause = SnapshotCause::directory_policy_changed;
        break;
      }
      offset += record->RecordLength;
    }
    if (!RevertToSelf()) ExitProcess(1);
    if (result.cause != SnapshotCause::none || result.cursor < next ||
        result.cursor == journal.NextUsn) return result;
    input.StartUsn = next;
  }
  return {input.StartUsn};
}

bool ServeScope(HANDLE pipe) {
  std::wstring request;
  if (!ReadRequest(pipe, request)) return false;
  std::wistringstream arguments(request);
  int protocol = 0;
  int hidden = 0;
  int expand = 0;
  uint64_t journal_id = 0, root_id = 0;
  int64_t cursor = 0;
  std::wstring encoded_root, encoded_volume, encoded_exclusion;
  if (!(arguments >> protocol >> journal_id >> cursor >> root_id >> hidden) ||
      protocol < 1 || protocol > kPolicyRefreshProtocol || cursor < 0 ||
      (hidden != 0 && hidden != 1)) return false;
  if (protocol >= 4 && (!(arguments >> expand) || (expand != 0 && expand != 1))) return false;
  if (!(arguments >> encoded_root >> encoded_volume)) return false;
  const auto root = Decode(encoded_root);
  const auto name = Decode(encoded_volume);
  if (!LocalPath(root)) return false;
  std::vector<std::wstring> exclusions;
  while (arguments >> encoded_exclusion) {
    const auto excluded = Decode(encoded_exclusion);
    if (!LocalPath(excluded) || Under(excluded, root) || exclusions.size() == 32)
      return false;
    if (Under(root, excluded)) exclusions.push_back(excluded);
  }
  if (!EnterClient(pipe)) return false;
  const auto drive = root.substr(0, 3);
  BY_HANDLE_FILE_INFORMATION root_info{};
  const bool allowed = VolumeMatches(drive, name) && RootInfo(root, hidden != 0, root_info);
  if (!RevertToSelf()) ExitProcess(1);
  if (!allowed) return false;

  Handle volume(CreateFileW(name.substr(0, name.size() - 1).c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, 0, nullptr));
  if (!volume.valid()) return false;
  USN_JOURNAL_DATA_V0 journal{};
  DWORD bytes = 0;
  const bool has_journal = DeviceIoControl(volume.value, FSCTL_QUERY_USN_JOURNAL,
      nullptr, 0, &journal, sizeof(journal), &bytes, nullptr) && bytes >= sizeof(journal);
  const auto current_root = Reference(root_info);
  const auto deadline = GetTickCount64() + 240000;
  ChangedFolders folders;
  JournalReplay replay{journal.NextUsn};
  if (!has_journal) replay.cause = SnapshotCause::journal_unavailable;
  else if (!journal_id) replay.cause = SnapshotCause::no_checkpoint;
  else if (journal_id != journal.UsnJournalID)
    replay.cause = SnapshotCause::journal_replaced;
  else if (current_root != root_id)
    replay.cause = SnapshotCause::root_changed;
  else if (cursor < journal.FirstUsn || cursor < journal.LowestValidUsn ||
           cursor > journal.NextUsn)
    replay.cause = SnapshotCause::cursor_unavailable;
  else if (expand)
    replay = {cursor, SnapshotCause::filename_coverage_expanded};
  else
    replay = ReadJournalChanges(pipe, volume.value, root, current_root, hidden != 0,
                                protocol, exclusions, journal, cursor, deadline, folders);
  const bool current = replay.cause == SnapshotCause::none;
  const bool expanding = replay.cause == SnapshotCause::filename_coverage_expanded;
  std::vector<BYTE> header;
  Append(header, uint32_t{current ? (folders.empty() ? 2u : 3u) : 1u});
  Append(header, has_journal ? journal.UsnJournalID : uint64_t{0});
  // An additive pass leaves old rows in place and resumes their original journal.
  Append(header, has_journal ? (current || expanding ? replay.cursor : journal.NextUsn)
                             : int64_t{0});
  Append(header, current_root);
  if (protocol >= 3) Append(header, static_cast<uint32_t>(replay.cause));
  if (!Send(pipe, header, deadline)) return false;
  if (!current) {
    Tree tree;
    if (!ReadTree(volume.value, tree, deadline, pipe) || !EnterClient(pipe)) return false;
    // Keep discovery bounded separately from publishing large, active streams.
    const auto publish_deadline = GetTickCount64() + 30 * 60 * 1000;
    const bool published = VolumeMatches(drive, name) &&
        RootInfo(root, hidden != 0, root_info) && Reference(root_info) == current_root &&
        Publish(pipe, root, hidden != 0, exclusions, tree, publish_deadline,
                protocol >= 2, expanding);
    if (!RevertToSelf()) ExitProcess(1);
    if (!published) return false;
  } else if (!folders.empty()) {
    for (const auto& [path, folder] : folders) {
      const auto hints = protocol >= kPolicyRefreshProtocol ? folder.hints :
          protocol >= 3 ? (folder.hints & kRefreshSubtree) : 0;
      AddEntry(header, path, folder.info, hints);
      if (header.size() >= 48 * 1024 && !Send(pipe, header, deadline)) return false;
    }
    Append(header, uint32_t{0});
    if (!Send(pipe, header, deadline)) return false;
  }
  // Wait briefly for the client to consume the response before disconnecting.
  BYTE ack = 0;
  const auto ack_time = GetTickCount64() + 2000;
  do {
    if (ReadFile(pipe, &ack, 1, &bytes, nullptr) || GetLastError() != ERROR_NO_DATA) break;
    Sleep(10);
  } while (GetTickCount64() < ack_time);
  return true;
}

void Report(DWORD state, DWORD error = NO_ERROR) {
  SERVICE_STATUS status{};
  status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
  status.dwCurrentState = state;
  status.dwControlsAccepted = state == SERVICE_RUNNING ? SERVICE_ACCEPT_STOP : 0;
  status.dwWin32ExitCode = error;
  SetServiceStatus(service_status, &status);
}

void WINAPI Control(DWORD control) {
  if (control == SERVICE_CONTROL_STOP) {
    Report(SERVICE_STOP_PENDING);
    SetEvent(stop_event);
  }
}

void WINAPI ServiceMain(DWORD, wchar_t**) {
  Handle stop(CreateEventW(nullptr, TRUE, FALSE, nullptr));
  stop_event = stop.value;
  service_status = RegisterServiceCtrlHandlerW(kService, Control);
  if (!service_status) return;
  Report(SERVICE_START_PENDING);
  PSECURITY_DESCRIPTOR security = nullptr;
  if (!stop.valid() || !ConvertStringSecurityDescriptorToSecurityDescriptorW(
          L"O:SYD:P(A;;GA;;;SY)(A;;0x12008b;;;IU)S:(ML;;NW;;;ME)",
          SDDL_REVISION_1, &security, nullptr)) {
    Report(SERVICE_STOPPED, ERROR_ACCESS_DENIED);
    return;
  }
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), security, FALSE};
  Handle pipe(CreateNamedPipeW(kPipe, PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
      PIPE_TYPE_BYTE | PIPE_NOWAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 64 * 1024, 4096,
      0, &attributes));
  LocalFree(security);
  if (!pipe.valid()) {
    Report(SERVICE_STOPPED, ERROR_ACCESS_DENIED);
    return;
  }
  SetPriorityClass(GetCurrentProcess(), BELOW_NORMAL_PRIORITY_CLASS);
  Report(SERVICE_RUNNING);
  while (WaitForSingleObject(stop.value, 25) == WAIT_TIMEOUT) {
    if (!ConnectNamedPipe(pipe.value, nullptr) && GetLastError() != ERROR_PIPE_CONNECTED)
      continue;
    try {
      ServeScope(pipe.value);
    } catch (...) {
      // Keep the service available after rejecting a failed request.
      if (!RevertToSelf()) ExitProcess(1);
    }
    DisconnectNamedPipe(pipe.value);
  }
  Report(SERVICE_STOPPED);
}

struct ScHandle {
  explicit ScHandle(SC_HANDLE value) : value(value) {}
  ~ScHandle() { if (value) CloseServiceHandle(value); }
  ScHandle(const ScHandle&) = delete;
  ScHandle& operator=(const ScHandle&) = delete;
  SC_HANDLE value;
};

std::wstring ServiceFolder() {
  wchar_t programs[MAX_PATH] = {};
  if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr, SHGFP_TYPE_CURRENT, programs)))
    return {};
  return std::wstring(programs) + L"\\IntelligentLocalSearch-Index";
}

bool KnownService(SC_HANDLE service, const std::wstring& command) {
  DWORD required = 0;
  QueryServiceConfigW(service, nullptr, 0, &required);
  if (!required || required > 32768) return false;
  std::vector<BYTE> buffer(required);
  auto* config = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(buffer.data());
  return QueryServiceConfigW(service, config, required, &required) &&
      command == config->lpBinaryPathName && config->dwServiceType == SERVICE_WIN32_OWN_PROCESS &&
      config->lpServiceStartName && _wcsicmp(config->lpServiceStartName, L"LocalSystem") == 0;
}

bool StopRegisteredService(SC_HANDLE service) {
  SERVICE_STATUS status{};
  if (!QueryServiceStatus(service, &status)) return false;
  if (status.dwCurrentState != SERVICE_STOPPED && status.dwCurrentState != SERVICE_STOP_PENDING &&
      !ControlService(service, SERVICE_CONTROL_STOP, &status)) return false;
  const auto deadline = GetTickCount64() + 15000;
  while (status.dwCurrentState != SERVICE_STOPPED && GetTickCount64() < deadline) {
    Sleep(100);
    if (!QueryServiceStatus(service, &status)) return false;
  }
  return status.dwCurrentState == SERVICE_STOPPED;
}

bool CopyReader(const wchar_t* executable, const std::wstring& target,
                SECURITY_ATTRIBUTES& attributes) {
  Handle input(CreateFileW(executable, GENERIC_READ, FILE_SHARE_READ, nullptr,
                          OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr));
  if (!input.valid()) return false;
  bool copied = false;
  {
    Handle output(CreateFileW(target.c_str(), GENERIC_WRITE, 0, &attributes,
                             CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
    if (!output.valid()) return false;
    BYTE buffer[32768];
    DWORD got = 0, written = 0;
    while (ReadFile(input.value, buffer, sizeof(buffer), &got, nullptr)) {
      if (!got) { copied = FlushFileBuffers(output.value); break; }
      if (!WriteFile(output.value, buffer, got, &written, nullptr) || written != got) break;
    }
  }
  if (!copied) DeleteFileW(target.c_str());
  return copied;
}

bool StartInstalledReader(SC_HANDLE service) {
  if (!StartServiceW(service, 0, nullptr)) {
    const auto error = GetLastError();
    if (error == ERROR_SERVICE_DISABLED) {
      if (!ChangeServiceConfigW(service, SERVICE_NO_CHANGE, SERVICE_DEMAND_START,
              SERVICE_NO_CHANGE, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr) ||
          !StartServiceW(service, 0, nullptr)) return false;
    } else if (error != ERROR_SERVICE_ALREADY_RUNNING) {
      return false;
    }
  }
  SERVICE_STATUS status{};
  const auto deadline = GetTickCount64() + 15000;
  while (QueryServiceStatus(service, &status)) {
    if (status.dwCurrentState == SERVICE_RUNNING) return true;
    if (status.dwCurrentState != SERVICE_START_PENDING || GetTickCount64() >= deadline)
      return false;
    Sleep(100);
  }
  return false;
}

bool InstallService() {
  wchar_t executable[32768] = {};
  const auto length = GetModuleFileNameW(nullptr, executable, static_cast<DWORD>(std::size(executable)));
  const auto folder = ServiceFolder();
  if (!length || length >= std::size(executable) || folder.empty()) return false;
  const auto target = folder + L"\\ils_ntfs_reader.exe";
  const auto command = L"\"" + target + L"\" --service";

  ScHandle manager(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE));
  if (!manager.value) return false;
  ScHandle existing(OpenServiceW(manager.value, kService,
      SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS | SERVICE_STOP | SERVICE_START | SERVICE_CHANGE_CONFIG));
  if (existing.value ? !KnownService(existing.value, command)
                     : GetLastError() != ERROR_SERVICE_DOES_NOT_EXIST) return false;

  PSECURITY_DESCRIPTOR security = nullptr;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          L"O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;FRFX;;;BU)",
          SDDL_REVISION_1, &security, nullptr)) return false;
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), security, FALSE};
  if (existing.value) {
    const auto flags = GetFileAttributesW(folder.c_str());
    if (flags == INVALID_FILE_ATTRIBUTES || !(flags & FILE_ATTRIBUTE_DIRECTORY) ||
        (flags & FILE_ATTRIBUTE_REPARSE_POINT)) {
      LocalFree(security);
      return false;
    }
    const auto stage = target + L".update-" + std::to_wstring(GetCurrentProcessId());
    const bool copied = CopyReader(executable, stage, attributes);
    LocalFree(security);
    if (!copied) return false;
    // Keep the previous reader until the replacement reports RUNNING.
    const auto backup = stage + L".previous";
    if (!StopRegisteredService(existing.value)) {
      DeleteFileW(stage.c_str());
      return false;
    }
    const auto flagsBefore = GetFileAttributesW(target.c_str());
    const bool present = flagsBefore != INVALID_FILE_ATTRIBUTES;
    if (present && ((flagsBefore & FILE_ATTRIBUTE_REPARSE_POINT) ||
        GetFileAttributesW(backup.c_str()) != INVALID_FILE_ATTRIBUTES ||
        GetLastError() != ERROR_FILE_NOT_FOUND)) {
      DeleteFileW(stage.c_str());
      return false;
    }
    const bool updated = present
        ? ReplaceFileW(target.c_str(), stage.c_str(), backup.c_str(), 0, nullptr, nullptr)
        : GetLastError() == ERROR_FILE_NOT_FOUND &&
          MoveFileExW(stage.c_str(), target.c_str(), MOVEFILE_WRITE_THROUGH);
    if (!updated) {
      DeleteFileW(stage.c_str());
      if (present && GetFileAttributesW(target.c_str()) == INVALID_FILE_ATTRIBUTES)
        MoveFileW(backup.c_str(), target.c_str());
      return false;
    }
    if (StartInstalledReader(existing.value)) {
      if (present) DeleteFileW(backup.c_str());
      return true;
    }
    if (present && StopRegisteredService(existing.value) &&
        MoveFileExW(backup.c_str(), target.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
      StartInstalledReader(existing.value);
    return false;
  }
  // A pre-existing path without an installed service is left untouched.
  if (!CreateDirectoryW(folder.c_str(), &attributes)) {
    LocalFree(security);
    return false;
  }
  const bool copied = CopyReader(executable, target, attributes);
  LocalFree(security);
  if (copied) {
    ScHandle service(CreateServiceW(manager.value, kService, L"Intelligent Local Search Index",
        SERVICE_CHANGE_CONFIG | SERVICE_START | SERVICE_QUERY_STATUS | WRITE_DAC | DELETE, SERVICE_WIN32_OWN_PROCESS,
        SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL, command.c_str(),
        nullptr, nullptr, nullptr, nullptr, nullptr));
    if (service.value && ConvertStringSecurityDescriptorToSecurityDescriptorW(
          L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;LCRP;;;IU)",
          SDDL_REVISION_1, &security, nullptr)) {
      const BOOL access = SetServiceObjectSecurity(service.value, DACL_SECURITY_INFORMATION, security);
      LocalFree(security);
      if (access) return StartInstalledReader(service.value);
    }
    if (service.value) DeleteService(service.value);
  }
  DeleteFileW(target.c_str());
  RemoveDirectoryW(folder.c_str());
  return false;
}

bool SameReader(const std::wstring& target) {
  wchar_t self[32768]{};
  const auto length = GetModuleFileNameW(nullptr, self, static_cast<DWORD>(std::size(self)));
  if (!length || length >= std::size(self)) return false;
  Handle a(CreateFileW(self, GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr));
  Handle b(CreateFileW(target.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                       OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
  if (!a.valid() || !b.valid()) return false;
  BYTE left[8192], right[8192];
  DWORD n = 0, m = 0;
  do {
    if (!ReadFile(a.value, left, sizeof(left), &n, nullptr) ||
        !ReadFile(b.value, right, sizeof(right), &m, nullptr) ||
        n != m || memcmp(left, right, n)) return false;
  } while (n);
  return true;
}

bool RemoveService() {
  const auto folder = ServiceFolder();
  if (folder.empty()) return false;
  const auto target = folder + L"\\ils_ntfs_reader.exe";
  ScHandle manager(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT));
  if (!manager.value) return false;
  {
    ScHandle service(OpenServiceW(manager.value, kService,
        SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS | SERVICE_STOP | DELETE));
    if (!service.value) return GetLastError() == ERROR_SERVICE_DOES_NOT_EXIST;
    const auto flags = GetFileAttributesW(folder.c_str());
    if (flags != INVALID_FILE_ATTRIBUTES && (flags & FILE_ATTRIBUTE_REPARSE_POINT)) return false;
    if (!KnownService(service.value, L"\"" + target + L"\" --service"))
      return false;
    const auto fileFlags = GetFileAttributesW(target.c_str());
    if (fileFlags == INVALID_FILE_ATTRIBUTES ? !cleanup::Missing()
        : ((fileFlags & FILE_ATTRIBUTE_REPARSE_POINT) || !SameReader(target))) return false;
    if (!StopRegisteredService(service.value) || !DeleteService(service.value)) return false;
  }
  if (!DeleteFileW(target.c_str()) && !cleanup::Missing()) return false;
  return RemoveDirectoryW(folder.c_str()) || cleanup::Missing();
}

}  // namespace

int APIENTRY wWinMain(HINSTANCE, HINSTANCE, wchar_t*, int) {
  int count = 0;
  auto arguments = CommandLineToArgvW(GetCommandLineW(), &count);
  if (!arguments) return 1;
  int result = 1;
  if (count == 2 && std::wstring_view(arguments[1]) == L"--install-service") {
    result = InstallService() ? 0 : 1;
  } else if (count == 2 && std::wstring_view(arguments[1]) == L"--remove-service") {
    result = RemoveService() ? 0 : 1;
  } else if (count == 2 && std::wstring_view(arguments[1]) == L"--uninstall-isearch") {
    if (!RemoveService()) result = 1;
    else result = cleanup::Profiles() ? 0 : 2;
  } else if (count == 2 && std::wstring_view(arguments[1]) == L"--service") {
    SERVICE_TABLE_ENTRYW table[] = {
        {const_cast<wchar_t*>(kService), ServiceMain}, {nullptr, nullptr}};
    result = StartServiceCtrlDispatcherW(table) ? 0 : 1;
  } else {
    result = RunNtfsReader(count, arguments);
  }
  LocalFree(arguments);
  return result;
}
