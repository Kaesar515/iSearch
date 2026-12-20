"""Stage the pinned, optional NVIDIA CUDA assets for the Windows preview."""

import argparse
import hashlib
from pathlib import Path
import shutil
import zipfile

ARCHIVES = {
    "llama-b12977-bin-win-cuda-12.4-x64.zip":
        "0a95aeee1a1289fb88b982f40885d9a404a5d924d127c8f8b75e6242a24a9591",
    "cudart-llama-bin-win-cuda-12.4-x64.zip":
        "8c79a9b226de4b3cacfd1f83d24f962d0773be79f1e7b75c6af4ded7e32ae1d6",
}
MODEL = "embeddinggemma-2-Q8_0.gguf"
MODEL_SHA = "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135"
SERVER_FILES = {
    "llama-server.exe", "llama-server-impl.dll", "llama-common.dll", "llama.dll",
    "mtmd.dll", "ggml.dll", "ggml-base.dll", "ggml-cuda.dll", "libomp.dll",
}
CUDA_LIBRARIES = {"cublas64_12.dll", "cublasLt64_12.dll", "cudart64_12.dll"}


def verify(path, expected):
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
            raise ValueError(f"{path.name} does not match the pinned SHA-256.")


def stage(assets, bundle):
    if not (bundle / "intelligent_local_search.exe").is_file():
        raise ValueError("Choose the Windows release directory containing the app.")
    for path, digest in {**ARCHIVES, MODEL: MODEL_SHA}.items():
        verify(assets / path, digest)
    target = bundle / "cuda"
    target.mkdir(exist_ok=True)
    notices = bundle / "third-party-notices" / "cuda"
    notices.mkdir(parents=True, exist_ok=True)
    remaining = SERVER_FILES | CUDA_LIBRARIES
    for archive_name in ARCHIVES:
        with zipfile.ZipFile(assets / archive_name) as archive:
            for entry in archive.infolist():
                name = Path(entry.filename).name
                if name in remaining or name.startswith("ggml-cpu-") and name.endswith(".dll"):
                    destination = target / name
                    remaining.discard(name)
                elif name.startswith(("LICENSE", "NOTICE")) and not entry.is_dir():
                    destination = notices / name
                else:
                    continue
                with archive.open(entry) as source, destination.open("wb") as output:
                    shutil.copyfileobj(source, output)
    if remaining:
        raise ValueError(f"CUDA archives omitted required files: {', '.join(sorted(remaining))}.")
    for name in ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"):
        if (bundle / name).is_file():
            shutil.copyfile(bundle / name, target / name)
    models = bundle / "models"
    models.mkdir(exist_ok=True)
    shutil.copyfile(assets / MODEL, models / MODEL)
    (notices / "Sources.txt").write_text(
        "llama.cpp b12977 (MIT): https://github.com/ggml-org/llama.cpp/blob/b12977/LICENSE\n"
        "NVIDIA CUDA 12.4: https://docs.nvidia.com/cuda/archive/12.4.0/eula/index.html\n"
        "EmbeddingGemma 2 GGUF (Apache 2.0): https://huggingface.co/ggml-org/embeddinggemma-2-GGUF\n",
        encoding="utf-8",
    )
    print("Staged verified optional CUDA assets.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--bundle", type=Path, required=True)
    arguments = parser.parse_args()
    stage(arguments.assets, arguments.bundle)
