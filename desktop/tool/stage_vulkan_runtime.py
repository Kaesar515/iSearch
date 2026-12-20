"""Stage the pinned, optional Vulkan assets for an iSearch Windows bundle."""

import argparse
from filecmp import cmp
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import zipfile

from stage_cuda_runtime import MODEL, MODEL_SHA, verify

ARCHIVE = "llama-b12977-bin-win-vulkan-x64.zip"
ARCHIVE_SHA = "7eb25d19b6279242eadcd6bca45a1ffb2660b7de7fe074014ae6e2dc739c511f"
LICENSES = {
    "LICENSE-llama.cpp": "94f29bbed6a22c35b992c5c6ebf0e7c92f13b836b90f36f461c9cf2f0f1d010d",
    "LICENSE-Apache-2.0": "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
}
OPENMP_LICENSE = "LICENSE-LLVM-OpenMP"
SERVER_FILES = {
    "llama-server.exe", "llama-server-impl.dll", "llama-common.dll", "llama.dll",
    "mtmd.dll", "ggml.dll", "ggml-base.dll", "ggml-vulkan.dll", "ggml-cpu-x64.dll",
    "libomp.dll",
}


def stage(assets, bundle, model=None):
    if not (bundle / "intelligent_local_search.exe").is_file():
        raise ValueError("Choose the Windows release directory containing the app.")
    target_model = bundle / "models" / MODEL
    if model is None:
        model = target_model if target_model.is_file() else assets / MODEL
    verify(model, MODEL_SHA)
    for name, digest in {ARCHIVE: ARCHIVE_SHA, **LICENSES}.items():
        verify(assets / name, digest)

    with TemporaryDirectory(prefix="vulkan-stage-", dir=bundle) as temporary:
        scratch = Path(temporary)
        runtime = scratch / "vulkan"
        notices = scratch / "third-party-notices" / "vulkan"
        runtime.mkdir()
        notices.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(assets / ARCHIVE) as archive:
            entries = {Path(entry.filename).name: entry for entry in archive.infolist() if not entry.is_dir()}
            missing = (SERVER_FILES | {OPENMP_LICENSE}) - entries.keys()
            if missing:
                raise ValueError(f"Vulkan archive omitted required files: {', '.join(sorted(missing))}.")
            for name, entry in entries.items():
                if name in SERVER_FILES or (name.startswith("ggml-cpu-") and name.endswith(".dll")):
                    destination = runtime / name
                elif name == OPENMP_LICENSE:
                    destination = notices / name
                else:
                    continue
                with archive.open(entry) as source, destination.open("wb") as output:
                    shutil.copyfileobj(source, output)

        for name in ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"):
            if (bundle / name).is_file():
                shutil.copyfile(bundle / name, runtime / name)
        if model.resolve() != target_model.resolve():
            (scratch / "models").mkdir()
            shutil.copyfile(model, scratch / "models" / MODEL)
        for name in LICENSES:
            shutil.copyfile(assets / name, notices / name)
        (notices / "Sources.txt").write_text(
            "llama.cpp b12977: https://github.com/ggml-org/llama.cpp/releases/tag/b12977\n"
            "EmbeddingGemma 2 GGUF: https://huggingface.co/ggml-org/embeddinggemma-2-GGUF\n"
            "The Vulkan loader and physical-device driver come from the host.\n",
            encoding="utf-8",
        )

        staged = [path for path in scratch.rglob("*") if path.is_file()]
        for path in sorted(staged, key=lambda source: source.name == "llama-server.exe"):
            destination = bundle / path.relative_to(scratch)
            if destination.is_file() and cmp(path, destination, shallow=False):
                continue
            destination.parent.mkdir(parents=True, exist_ok=True)
            path.replace(destination)
    print("Staged verified optional Vulkan assets.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--model", type=Path, help="Use an existing verified GGUF from another directory.")
    arguments = parser.parse_args()
    stage(arguments.assets, arguments.bundle, arguments.model)
