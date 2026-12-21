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

The published RC-02 Full installer includes CPU inference. Developers can separately stage [NVIDIA CUDA](../../desktop/tool/stage_cuda_runtime.py) or [Vulkan](../../desktop/tool/stage_vulkan_runtime.py) for text embedding. Automatic selection can fall back to another backend. A GPU option does not imply every task runs there. Filename lookup, permissions and database access remain separate. Check diagnostics for the actual processing device.

## Windows installer

The [preview](https://github.com/Kaesar515/iSearch/releases/tag/v1.3.0-rc.2) is unsigned. Check the SHA-256 on the release page before running it. Full setup includes local CPU models and shared FFmpeg libraries. Compact setup installs the filename app. Neither includes separate CUDA or Vulkan packages. Setup requests administrator permission for Program Files and offers to install the shared NTFS service. Close older app instances first.

The app uses the normal Windows user profile. Data from a development launcher with an alternate profile does not automatically appear. Uninstall retains indexes and the shared service. To remove the service, use Settings → Advanced before uninstalling, only if no other installation needs it.

To build the [installer](../../installer/windows.iss), prepare a clean staging directory with core and contents subdirectories. Put the compiled runner, helpers, Flutter data, required runtime DLLs and notices in core. Put verified LiteRT, PDFium, media, model files and their notices in contents, preserving paths relative to the app. Leave out development launchers, caches, symbols and build metadata. Run Inno Setup 6.7.4 from the repository root with the staging directory supplied as an absolute path.

```powershell
ISCC.exe /DBundle=C:\staging installer\windows.iss
```
