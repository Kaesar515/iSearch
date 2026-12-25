# Build iSearch on Windows

Use Windows x64, Git, Flutter with Dart 3.12 or later within Dart 3, Visual Studio with Desktop development with C++ and the Windows SDK. Check the Windows toolchain with `flutter doctor -v`. The first build needs network access for packages and native assets.

From the repository root in PowerShell, run

```powershell
cd desktop
flutter pub get --enforce-lockfile
flutter build windows --release --no-pub
flutter test --no-pub
dart analyze lib test tool
```

Open `build/windows/x64/runner/Release/intelligent_local_search.exe`. Keep the files in the release directory together. Select a small test folder on a local NTFS drive. Approve service setup if prompted. Search for a known filename, then add a file and check that it appears.

## Optional content search

Compiling the shell does not supply the complete model bundle. Use Python 3 to inspect the staging tools below. They take independently obtained assets and check pinned hashes. Use the Release directory above for the bundle. Keep downloaded assets outside version control.

```powershell
python tool/stage_content_runtime.py --help
python tool/stage_media_runtime.py --list-artifacts
python tool/stage_cuda_runtime.py --help
python tool/stage_vulkan_runtime.py --help
```

[Runtime pins](../../desktop/tool/runtime.json) identify text, vision and sound models. The content staging tool also expects a matching LiteRT wheel, license and PDFium archive. Media decoding requires the media bundle. GPU support depends on compatible hardware, drivers and staged libraries. Review the terms of each asset before redistribution.

## Troubleshooting

If you skipped the shared service during RC-02 setup, use Settings → Advanced to install it. An old index may still show results while updates are unavailable.

- If a verified download fails, check access to the named host. Keep checksum verification enabled.
- If a test skips an optional device or model, record the skip separately.
- To measure filename lookup, run `dart run tool/benchmark_lookup.dart 100000`. Compare with [the measurement notes](../evaluation/Results.md).
- To report a problem, include app version, device and steps using sample files. Remove personal paths, document text and sharing credentials.

## Processing devices

The RC-03 Full installer includes CPU inference and Vulkan text acceleration. Developers can separately stage [NVIDIA CUDA](../../desktop/tool/stage_cuda_runtime.py) or [Vulkan](../../desktop/tool/stage_vulkan_runtime.py) for text embedding. Automatic selection can fall back to another backend. A GPU option does not imply every task runs there. Filename lookup, permissions and database access remain separate. Check diagnostics for the actual processing device.

## Windows installer

The [preview](https://github.com/Kaesar515/iSearch/releases/tag/v1.3.0-rc.3) is unsigned. Check the SHA-256 on the release page before running it. Full setup includes local CPU models and shared FFmpeg libraries. Compact setup installs the filename app. Both require the shared NTFS service and administrator permission. CUDA is excluded from this installer. Close older app instances first.

The app uses the normal Windows user profile. Data from a development launcher with an alternate profile does not automatically appear. RC-03 uninstall retains indexes and the shared service. To remove the service, use Settings → Advanced before uninstalling, only if no other installation needs it.

### RC-03 source build

Full and Compact require the shared NTFS service. Setup checks the registered path, process type and account before updating a known service. It starts the helper and waits for a running state before copying the app. Failure blocks setup. Close running copies and retry. A shared service update can remain after a later cancellation or installation failure. User indexes remain in the user profile.

To build the [installer](../../installer/windows.iss), prepare a clean staging directory with core and contents subdirectories. Put the compiled runner, helpers, Flutter data, required runtime DLLs and notices in core. Put verified LiteRT, PDFium, media, model files and their notices in contents, preserving paths relative to the app. Leave out development launchers, caches, symbols and build metadata. Run Inno Setup 6.7.4 from the repository root with the staging directory supplied as an absolute path.

```powershell
ISCC.exe /DBundle=C:\staging installer\windows.iss
```

For the GPU variant, copy core and contents into a merged `check` folder next to them. Run `python desktop/tool/stage_vulkan_runtime.py --assets <verified-assets> --bundle <check> --model <pinned-gguf>` and add `/DWithVulkan` to ISCC. This includes the Vulkan worker, model and notices. CUDA stays separate. Check redistribution terms before distributing any new runtime.

To smoke test a merged folder set `ILS_VERIFY_RELEASE_DIR` to its absolute path, `ILS_VERIFY_SKIP_LIVE_SERVICE=1` and `ILS_VERIFY_PROCESSOR` to `cpu`, `vulkan` or `cuda`. Run `python desktop/tool/verify_package.py`. For a fallback test use a disposable Vulkan-only copy without ggml-vulkan.dll, set the processor to `auto` and set `ILS_VERIFY_EXPECT_CPU=1`. This checks vector creation. Test service installation and rollback separately on an isolated Windows machine.

## RC-05 installation folder

Run the new installer directly after closing all copies. A first installation defaults to Program Files. On upgrade, setup uses the existing 64-bit machine registration for the same AppId, including installations on another local fixed drive. It checks both stored paths, the registered uninstaller, the app executable and the NTFS reader before touching the service. Missing files, reparse points, inconsistent registrations and conflicting directory overrides block the update. Reconnect the original drive and retry without a directory override. Keep the existing installation and index while diagnosing any remaining errors.

RC-05 also checks the cleanup helper against its build-time SHA-256 before launching it during uninstall. The shared service has its own system location independent of the app folder.

## RC-04 and later updates and removal

Keep the same AppId across updates. Close all iSearch windows first. Setup checks the service account, command and type, stops a known service, and swaps the staged executable into place. It keeps a backup until the new service reaches Running. A failed start triggers a best-effort restore and restart. Setup does not invoke profile cleanup. A later installation failure can leave an updated shared service. A failed fresh install attempts to remove a newly created service.

The uninstall confirmation covers all standard Windows accounts on this machine. Silent uninstallation has the same deletion scope without the interactive prompt. Use the installer directly for updates. Avoid uninstall-before-install deployment scripts.

The helper verifies the service and compares its reader with the packaged executable before removal. A mismatch prevents cleanup. A missing service is tolerated. The [profile cleaner](../../desktop/windows/runner/profile_cleanup.h) only looks under registered standard profiles in AppData/Local/IntelligentLocalSearch. It recognizes SQLite schema markers, paired WAL headers, workspace settings, MCP descriptors and specific XNNPACK caches. Unknown files, custom roots, links, busy databases, recovery journals and unrecognized cache formats can leave residual data. It does not recursively delete profile directories or follow paths stored in the index. The uninstaller logs incomplete cleanup.

Before publication, use a disposable Windows VM for an elevated fresh installation, an in-place update from RC-03, cancellation, disabled service repair, removal and reinstall. Include a second user. Check that the service starts, the index survives the update, cancellation preserves both, and confirmed removal clears recognized profiles while original files and unrelated sentinels keep their hashes. Check a mismatched reader refuses removal and that a failed update restores the previous helper. Do not use personal profiles for these tests.

### Checking GPU indexing

In Settings → Performance, Auto and GPU preferred try the installed CUDA runtime with an NVIDIA driver, then Vulkan when available. Check the last device used for documents. Quiet and Balanced leave breaks between batches. Full power removes scheduled breaks and offers 32 or 64 passages per batch. These are batch limits, not GPU utilization targets. A cold Vulkan start may take over a minute.

From desktop, run `dart tool/benchmark_document_indexing.dart <absolute-runtime-folder> gpu 8` with a staged GPU runtime. This checks generated documents, meaning queries and one edit. Use `cpu` for a CPU control. A GPU run fails the check if any document passage needed CPU embedding. Compare the actual processor and passage counts before comparing elapsed times.
