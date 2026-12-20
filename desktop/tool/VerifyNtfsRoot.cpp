#include <iostream>
#include <set>

#include "../windows/runner/ntfs_reader.cpp"

bool VerifyCoverage(const std::wstring& scope) {
  Tree tree;
  const auto ordinary = scope + L"\\Ordinary";
  const auto excluded = scope + L"\\Excluded";
  const auto hidden = scope + L"\\Hidden";
  const auto visible_programs = ordinary + L"\\Program Files";
  const auto hidden_programs = hidden + L"\\Program Files";
  const auto excluded_programs = excluded + L"\\Program Files";
  const auto add = [&](const std::wstring& parent, const std::wstring& name,
                       bool directory) {
    BY_HANDLE_FILE_INFORMATION parent_info{}, child_info{};
    if (!RootInfo(parent, true, parent_info) ||
        !Info(parent + L"\\" + name, true, child_info, FILE_READ_ATTRIBUTES)) return false;
    tree.emplace(Reference(parent_info), Node{Reference(child_info), name, directory});
    return true;
  };
  if (!add(scope, L"Ordinary", true) || !add(scope, L"Hidden", true) ||
      !add(scope, L"Excluded", true) ||
      !add(ordinary, L"Keep.txt", false) ||
      !add(ordinary, L"Program Files", true) ||
      !add(hidden, L"Program Files", true) ||
      !add(excluded, L"Program Files", true) ||
      !add(visible_programs, L"New.txt", false) ||
      !add(hidden_programs, L"Hidden.txt", false) ||
      !add(excluded_programs, L"Excluded.txt", false)) return false;
  Handle reader, writer;
  if (!CreatePipe(&reader.value, &writer.value, nullptr, 8192) ||
      !Publish(writer.value, scope, false, {excluded}, tree,
               GetTickCount64() + 5000, true, true)) return false;
  std::vector<BYTE> buffer(8192);
  DWORD bytes = 0;
  if (!ReadFile(reader.value, buffer.data(), static_cast<DWORD>(buffer.size()), &bytes, nullptr)) {
    return false;
  }
  std::set<std::wstring> found;
  for (size_t offset = 0; offset + sizeof(uint32_t) <= bytes;) {
    uint32_t units = 0;
    std::memcpy(&units, buffer.data() + offset, sizeof(units));
    if (!units) return found == std::set<std::wstring>{
        visible_programs, visible_programs + L"\\New.txt"};
    constexpr size_t header = 24;
    const size_t path_bytes = units * sizeof(wchar_t);
    if (header + path_bytes > bytes - offset) return false;
    std::wstring path(units, L'\0');
    std::memcpy(path.data(), buffer.data() + offset + header, path_bytes);
    found.insert(std::move(path));
    offset += header + path_bytes;
  }
  return false;
}

bool VerifyPolicyReplay(const std::wstring& scope) {
  const auto ordinary = scope + L"\\Ordinary";
  const auto hidden = scope + L"\\Hidden";
  const auto excluded = scope + L"\\Excluded";
  const auto junction = scope + L"\\Junction";
  const DWORD junction_attributes = GetFileAttributesW(junction.c_str());
  if (junction_attributes == INVALID_FILE_ATTRIBUTES ||
      !(junction_attributes & FILE_ATTRIBUTE_REPARSE_POINT)) return false;
  constexpr auto directory = FILE_ATTRIBUTE_DIRECTORY;
  ChangedFolders folders;
  const auto change = [&](const std::wstring& path, DWORD reason, int protocol = 5) {
    return QueueChildChange(scope, path, false, protocol, directory, reason,
                            {excluded}, folders);
  };
  if (!change(ordinary, USN_REASON_SECURITY_CHANGE, 4) || !folders.empty())
    return false;
  if (change(ordinary, USN_REASON_SECURITY_CHANGE) ||
      folders.size() != 2 || folders.at(scope).hints != 0 ||
      folders.at(ordinary).hints != (kRefreshSubtree | kSecurityRefresh))
    return false;
  if (change(ordinary, USN_REASON_REPARSE_POINT_CHANGE) ||
      change(ordinary, USN_REASON_FILE_CREATE) ||
      folders.at(ordinary).hints != (kRefreshSubtree | kSecurityRefresh | kReparseRefresh))
    return false;
  folders.clear();
  if (change(excluded, USN_REASON_SECURITY_CHANGE) || !folders.empty()) return false;
  if (change(hidden, USN_REASON_SECURITY_CHANGE) ||
      change(junction, USN_REASON_REPARSE_POINT_CHANGE) || folders.size() != 1 ||
      folders.at(scope).hints != (kSecurityRefresh | kReparseRefresh)) return false;

  folders.clear();
  BY_HANDLE_FILE_INFORMATION info{};
  if (!RootInfo(scope, false, info)) return false;
  USN_RECORD_V2 root_event{};
  root_event.FileAttributes = directory;
  root_event.FileReferenceNumber = Reference(info);
  root_event.Reason = USN_REASON_SECURITY_CHANGE;
  // Root records can have a leaf name that fails normal filename validation.
  return !ScopeChange(nullptr, scope, Reference(info), false, 5, {}, root_event, folders) &&
      folders.size() == 1 && folders.at(scope).hints == (kRefreshSubtree | kSecurityRefresh);
}

int wmain(int argc, wchar_t** argv) {
  for (const auto* name : {L"Windows", L"Program Files", L"Program Files (x86)",
                           L"AppData", L"ProgramData"}) {
    if (!EligibleName(name) || !CoverageAddedName(name)) {
      std::cerr << "Ordinary program paths must be eligible for filename coverage.\n";
      return 1;
    }
  }
  if (EligibleName(L".ssh") || EligibleName(L"System Volume Information") ||
      CoverageAddedName(L"Regular folder")) return 1;
  if (DirectoryPolicyHints(FILE_ATTRIBUTE_DIRECTORY, kTopologyReasons) != 0 ||
      DirectoryPolicyHints(FILE_ATTRIBUTE_DIRECTORY, USN_REASON_SECURITY_CHANGE) != kSecurityRefresh ||
      DirectoryPolicyHints(FILE_ATTRIBUTE_DIRECTORY, USN_REASON_REPARSE_POINT_CHANGE) != kReparseRefresh ||
      DirectoryPolicyHints(0, USN_REASON_SECURITY_CHANGE) != 0 ||
      JournalBatchFull(4095, 126) || !JournalBatchFull(4096, 126) ||
      !JournalBatchFull(4095, 127)) {
    std::cerr << "Journal routing and batching checks failed.\n";
    return 1;
  }
  if ((argc < 3 || argc > 5) || !LocalPath(argv[1]) || !LocalPath(argv[2])) return 2;
  const std::wstring scope = argv[1];
  const std::wstring hidden = argv[2];
  const auto drive = scope.substr(0, 3);
  BY_HANDLE_FILE_INFORMATION info{};
  if (!RootInfo(drive, false, info) || !RootInfo(scope, false, info)) {
    std::cerr << "A readable drive root and its visible folder must be eligible.\n";
    return 1;
  }
  if (RootInfo(hidden, false, info) || !RootInfo(hidden, true, info)) {
    std::cerr << "A hidden descendant must follow the hidden-items preference.\n";
    return 1;
  }
  if (argc == 4) {
    const std::wstring_view check = argv[3];
    if (check == L"--coverage" && VerifyCoverage(scope)) {
      std::cout << "Additive coverage respected hidden folders and explicit exclusions.\n";
    } else if (check == L"--policy" && VerifyPolicyReplay(scope)) {
      std::cout << "Policy repair routing passed for accessible, hidden, excluded and junction branches.\n";
    } else {
      std::cerr << "Unexpected result in the native fixture.\n";
      return 1;
    }
  }
  if (argc == 5) {
    if (!LocalPath(argv[3]) || !LocalPath(argv[4])) return 2;
    if (Info(argv[3], false, info) || !Info(argv[3], false, info, FILE_READ_ATTRIBUTES)) {
      std::cerr << "A contents-denied file can still have readable metadata.\n";
      return 1;
    }
    if (Info(argv[4], false, info, FILE_READ_ATTRIBUTES)) {
      std::cerr << "A file that denies metadata access is ineligible.\n";
      return 1;
    }
    std::cout << "Filename and content permission checks passed.\n";
  }
  std::cout << "Drive-root and hidden-descendant checks passed.\n";
  return 0;
}
