"""Stage checksum-pinned Windows x64 content-search assets alongside the app."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = json.loads((Path(__file__).with_name("runtime.json")).read_bytes())
PDFIUM_ARCHIVE = "7af887b8d1644395b5b2f536c67e58c8901e6cd5d3ae78b6d1aa94e6cb92017f"
PDFIUM_DLL = "c77f05e64e9f096bf2f1259cb0223510463c895232e4aa4eca210a4f5c972341"
LITERT_LICENSE = "c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4"
# Windows SDK x64 DXC redistributables, file version 1.8.2502.11.
DXC_REDIST = {
    "dxcompiler.dll": "b855ee494c60a5dd0638d4574bc4d728c87fac5d415b9be3122058b5adefda77",
    "dxil.dll": "2ae215743ca9c9c5ccfe4d53856e582c234a300a3186fc987c1d2bbe0738c50a",
}


def verify(path, expected):
    with path.open("rb") as stream:
        found = hashlib.file_digest(stream, "sha256").hexdigest()
    if found != expected:
        raise ValueError(f"{path.name} does not match the pinned SHA-256.")


def stage(
    wheel, pdfium, litert_license, bundle, model, dxc_redist,
    vision_model=None, audio_model=None,
):
    if not (bundle / "intelligent_local_search.exe").is_file():
        raise ValueError("Choose the Windows release directory containing the app.")
    verify(wheel, MANIFEST["cpuReference"]["wheelSha256"]["windows-x64"])
    verify(pdfium, PDFIUM_ARCHIVE)
    verify(litert_license, LITERT_LICENSE)
    model_sources = {
        kind: source
        for kind, source in (
            ("text", model), ("vision", vision_model), ("audio", audio_model),
        )
        if source is not None
    }
    for kind, source in model_sources.items():
        verify(source, MANIFEST["models"][kind]["sha256"])
    if dxc_redist is not None:
        for name, expected in DXC_REDIST.items():
            verify(dxc_redist / name, expected)

    record = MANIFEST["directAbiProbe"]["windows-x64"]
    notices = bundle / "third-party-notices"
    lite_notices = notices / "litert-lm"
    pdf_notices = notices / "pdfium"
    lite_notices.mkdir(parents=True, exist_ok=True)
    pdf_notices.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(litert_license, lite_notices / "LICENSE.txt")
    with zipfile.ZipFile(wheel) as archive:
        binary = archive.read(record["member"])
        if hashlib.sha256(binary).hexdigest() != record["sha256"]:
            raise ValueError("LiteRT-LM library SHA-256 mismatch.")
        (bundle / "litert-lm.dll").write_bytes(binary)
        for name in archive.namelist():
            path = Path(name)
            if ".dist-info/licenses/" in name and not name.endswith("/"):
                (lite_notices / path.name).write_bytes(archive.read(name))
    with tarfile.open(pdfium, mode="r:gz") as archive:
        binary = archive.extractfile("bin/pdfium.dll").read()
        if hashlib.sha256(binary).hexdigest() != PDFIUM_DLL:
            raise ValueError("PDFium library SHA-256 mismatch.")
        (bundle / "pdfium.dll").write_bytes(binary)
        for member in archive.getmembers():
            if member.isfile() and (
                member.name == "LICENSE" or member.name.startswith("licenses/")
            ):
                (pdf_notices / Path(member.name).name).write_bytes(
                    archive.extractfile(member).read()
                )
    if model_sources:
        models = bundle / "models"
        models.mkdir(exist_ok=True)
        for kind, source in model_sources.items():
            filename = MANIFEST["models"][kind]["file"]
            shutil.copyfile(source, models / filename)
            print(f"Staged verified model {filename}.")
    if dxc_redist is not None:
        for name in DXC_REDIST:
            shutil.copyfile(dxc_redist / name, bundle / name)
        print("Staged verified Windows shader compiler libraries for the GPU worker.")
    print("Staged verified LiteRT-LM and PDFium Windows x64 assets.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wheel", type=Path, required=True)
    parser.add_argument("--pdfium", type=Path, required=True)
    parser.add_argument("--litert-license", type=Path, required=True)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--vision-model", type=Path)
    parser.add_argument("--audio-model", type=Path)
    parser.add_argument("--dxc-redist", type=Path, help="Windows SDK Redist/D3D/x64 directory")
    args = parser.parse_args()
    stage(
        args.wheel, args.pdfium, args.litert_license, args.bundle,
        args.model, args.dxc_redist, args.vision_model, args.audio_model,
    )
