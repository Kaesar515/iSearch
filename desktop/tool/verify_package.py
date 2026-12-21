"""Exercise the Windows package with synthetic saved profiles."""

import ctypes
from contextlib import closing
from filecmp import cmp
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import time

DESKTOP = Path(__file__).resolve().parents[1]
RELEASE = Path(os.environ.get(
    "ILS_VERIFY_RELEASE_DIR", DESKTOP / "build/windows/x64/runner/Release"
)).resolve()
EXE = RELEASE / "intelligent_local_search.exe"


def open_database(file, readonly=False):
    return sqlite3.connect(file.as_uri() + ("?mode=ro" if readonly else "?mode=rwc"), uri=True)


def seed(profile, root, volume, version=1):
    database = profile / "IntelligentLocalSearch/metadata.sqlite"
    database.parent.mkdir(parents=True)
    source = (DESKTOP / "lib/metadata.dart").read_text(encoding="utf-8")
    schema = re.search(r"CREATE TABLE settings\b.*?PRAGMA user_version = 1;", source, re.S)[0]
    with closing(open_database(database)) as db, db:
        db.executescript(schema)
        db.execute("UPDATE settings SET configured = 1")
        db.execute("INSERT INTO scope(root, volume, include_hidden) VALUES (?, ?, 0)", (str(root), volume))
        if version == 2:
            upgrade = re.search(r"ALTER TABLE file_entry ADD COLUMN is_directory\b.*?PRAGMA user_version = 2;", source, re.S)[0]
            db.executescript(upgrade)
            db.execute("UPDATE settings SET paused = 1")
            file = root / "saved.txt"
            file.write_text("synthetic", encoding="utf-8")
            db.execute("INSERT INTO file_entry VALUES (1, ?, 'saved.txt', 'saved.txt', '.txt', 0, 9, 0)", (str(file),))
            db.execute("INSERT INTO scope_entry VALUES (1, 1, 0)")
    return database


def launch(profile, explicit_profile=None):
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = subprocess.SW_HIDE
    environment = {**os.environ, "LOCALAPPDATA": str(profile)}
    environment.pop("ILS_PROFILE_ROOT", None)
    if explicit_profile is not None:
        environment["ILS_PROFILE_ROOT"] = str(explicit_profile)
    return subprocess.Popen([str(EXE)], cwd=RELEASE, startupinfo=startup,
                            env=environment)


def wait_for(process, database, predicate, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"Windows app stopped with exit code {process.returncode}.")
        try:
            with closing(open_database(database, readonly=True)) as db:
                if predicate(db):
                    return
        except sqlite3.OperationalError:
            pass
        time.sleep(0.1)
    raise RuntimeError("The Windows app did not publish the expected index state.")


def stop(process):
    if process.poll() is None:
        process.terminate()
        process.wait(timeout=10)


def migrated_name_index(db):
    return (
        db.execute("PRAGMA user_version").fetchone() == (8,)
        and db.execute("SELECT paused FROM settings").fetchone() == (1,)
        and db.execute("SELECT folded_name FROM file_entry").fetchone() == ("saved.txt",)
        and db.execute("SELECT name_key FROM file_entry").fetchone() == ("saved.txt",)
        and db.execute("SELECT theme, keep_history FROM settings").fetchone() == ("system", 0)
        and db.execute("SELECT selection_mode FROM settings").fetchone() == ("selected",)
        and db.execute("SELECT result_view FROM settings").fetchone() == ("details",)
        and db.execute("SELECT count(*) FROM scope_entry").fetchone() == (1,)
        and db.execute("SELECT coverage_revision FROM scope").fetchone() == (0,)
        and db.execute("SELECT count(*) FROM sqlite_schema WHERE name = 'file_name_lookup'").fetchone() == (1,)
    )


def has_service():
    advapi = ctypes.windll.advapi32
    advapi.OpenSCManagerW.restype = ctypes.c_void_p
    advapi.OpenServiceW.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p, ctypes.c_ulong]
    advapi.OpenServiceW.restype = ctypes.c_void_p
    advapi.CloseServiceHandle.argtypes = [ctypes.c_void_p]
    manager = advapi.OpenSCManagerW(None, None, 1)
    if not manager:
        raise OSError("Could not query the Windows service manager.")
    try:
        service = advapi.OpenServiceW(manager, "IntelligentLocalSearchIndex", 4)
        if service:
            advapi.CloseServiceHandle(service)
        return bool(service)
    finally:
        advapi.CloseServiceHandle(manager)


def main():
    scratch = (DESKTOP / ".dart_tool").resolve()
    with tempfile.TemporaryDirectory(prefix="index-package-", dir=scratch) as temporary:
        workspace = Path(temporary)
        root = workspace / "Corpus"
        root.mkdir()
        volume = ctypes.create_unicode_buffer(64)
        if not ctypes.windll.kernel32.GetVolumeNameForVolumeMountPointW(root.anchor, volume, len(volume)):
            raise OSError("Could not identify the fixture volume.")

        broad_profile = workspace / "broad-profile"
        # A nonmatching volume makes the drive scope safe even if migration fails.
        broad_db = seed(broad_profile, root.anchor, "synthetic-unmounted-volume")
        process = launch(broad_profile)
        try:
            wait_for(process, broad_db, lambda db: db.execute("SELECT paused FROM settings").fetchone() == (1,))
        finally:
            stop(process)
        print("Packaged v1 whole-drive profile migrated with indexing paused.")

        saved = workspace / "SavedCorpus"
        saved.mkdir()
        saved_profile = workspace / "saved-profile"
        saved_db = seed(saved_profile, saved, volume.value, version=2)
        process = launch(saved_profile)
        try:
            wait_for(process, saved_db, migrated_name_index)
        finally:
            stop(process)
        print("Packaged v2 index migrated with saved data, scopes and pause state.")

        with closing(open_database(saved_db)) as db, db:
            db.execute("ALTER TABLE settings DROP COLUMN result_view")
            db.execute("ALTER TABLE scope DROP COLUMN coverage_revision")
            db.execute("PRAGMA user_version = 6")
            db.execute("INSERT INTO journal_checkpoint VALUES (1, 41, 257, 12)")
        process = launch(saved_profile)
        try:
            wait_for(process, saved_db, lambda db:
                     migrated_name_index(db) and
                     db.execute("SELECT journal_id, cursor, root_id FROM journal_checkpoint").fetchone()
                     == (41, 257, 12))
        finally:
            stop(process)
        print("Packaged v6 profile kept its saved results and journal checkpoint.")

        with closing(open_database(saved_db)) as db, db:
            db.execute("ALTER TABLE scope DROP COLUMN coverage_revision")
            db.execute("PRAGMA user_version = 7")
        process = launch(saved_profile)
        try:
            wait_for(process, saved_db, lambda db:
                     migrated_name_index(db) and
                     db.execute("SELECT journal_id, cursor, root_id FROM journal_checkpoint").fetchone()
                     == (41, 257, 12))
        finally:
            stop(process)
        print("Packaged v7 profile queued the visible coverage update and kept its saved results and cursor.")

        fresh_profile = workspace / "fresh-profile"
        process = launch(saved_profile, explicit_profile=fresh_profile)
        try:
            wait_for(process, fresh_profile / "IntelligentLocalSearch/metadata.sqlite", lambda db:
                     db.execute("SELECT configured, paused, theme FROM settings").fetchone() == (0, 0, "system"))
        finally:
            stop(process)
        with closing(open_database(saved_db, readonly=True)) as db:
            if not migrated_name_index(db):
                raise RuntimeError("The explicit test profile changed the saved index.")
        print("Packaged app opened the explicit fresh profile and preserved the saved one.")
        if (RELEASE / "models/embeddinggemma-2-text-270m.litertlm").is_file():
            consented_root = workspace / "ConsentedCorpus"
            consented_root.mkdir()
            consented_profile = workspace / "consented-profile"
            consented_db = seed(consented_profile, consented_root, volume.value, version=2)
            content_db = consented_db.with_name("content.sqlite")
            backend = os.environ.get("ILS_VERIFY_PROCESSOR", "cuda" if os.environ.get("ILS_VERIFY_CUDA") == "1" else "auto")
            if backend not in ("auto", "cpu", "cuda", "vulkan"):
                raise ValueError("Invalid ILS_VERIFY_PROCESSOR")
            accelerated = backend in ("cuda", "vulkan")
            if accelerated and not (RELEASE / backend / "llama-server.exe").is_file():
                raise RuntimeError(f"Missing {backend} runtime")
            process = launch(consented_profile)
            try:
                wait_for(process, consented_db, migrated_name_index)
                if accelerated:
                    wait_for(process, content_db, lambda db: db.execute(
                        "SELECT 1 FROM options WHERE name='cuda-profile'"
                    ).fetchone() == (1,))
            finally:
                stop(process)
            with closing(open_database(consented_db)) as db, db:
                # Set the first-launch scope choice through its persisted state.
                db.execute("UPDATE content_catalog SET enabled = 1")
            if backend != "auto":
                with closing(open_database(content_db)) as db, db:
                    db.execute("INSERT OR REPLACE INTO options VALUES ('processor',?)", (backend,))
            vector_column = "cuda_ready" if accelerated else "vector_ready"
            ready = f"p.{vector_column} = 1"
            if backend == "auto" and os.environ.get("ILS_VERIFY_EXPECT_CPU") != "1":
                ready = "(p.vector_ready = 1 OR p.cuda_ready = 1)"
            process = launch(consented_profile)
            try:
                wait_for(process, content_db, lambda db: db.execute(
                    "SELECT p.body FROM passage p JOIN document d ON d.id = p.document_id "
                    f"WHERE d.path = ? AND {ready}",
                    (str(consented_root / "saved.txt"),),
                ).fetchone() == ("synthetic",), timeout=45)
            finally:
                stop(process)
            mode = f" with {backend}"
            print(f"Packaged content worker started from saved consent and embedded an approved file{mode}.")
        if os.environ.get("ILS_VERIFY_SKIP_LIVE_SERVICE") == "1":
            print("Live service check skipped to avoid competing with the running owner app.")
            return

        selected_profile = workspace / "folder-profile"
        selected_db = seed(selected_profile, root, volume.value)
        folder = root / "Project folders"
        folder.mkdir()
        (folder / "existing.txt").write_text("synthetic", encoding="utf-8")
        process = launch(selected_profile)
        try:
            if not has_service():
                wait_for(process, selected_db, lambda db: db.execute("PRAGMA user_version").fetchone() == (8,))
                time.sleep(2)
                with closing(open_database(selected_db, readonly=True)) as db:
                    assert db.execute("SELECT count(*) FROM file_entry").fetchone() == (0,)
                    assert db.execute("SELECT count(*) FROM journal_checkpoint").fetchone() == (0,)
                print("Without the service, the package preserves the scope and skips the old full walk.")
                return
            installed_reader = Path(os.environ["ProgramFiles"]) / "IntelligentLocalSearch-Index/ils_ntfs_reader.exe"
            bundled_reader = RELEASE / "ils_ntfs_reader.exe"
            if not installed_reader.is_file() or not cmp(installed_reader, bundled_reader, shallow=False):
                wait_for(process, selected_db, lambda db: db.execute("PRAGMA user_version").fetchone() == (8,))
                print("Live service check pending. Windows has a different reader installed.")
                return
            wait_for(process, selected_db, lambda db: db.execute(
                "SELECT is_directory FROM file_entry WHERE name = ?", (folder.name,)
            ).fetchone() == (1,), timeout=45)
            downloaded = folder / "downloaded.txt"
            downloaded.write_text("synthetic", encoding="utf-8")
            wait_for(process, selected_db, lambda db: db.execute(
                "SELECT count(*) FROM file_entry WHERE name = 'downloaded.txt'"
            ).fetchone() == (1,))
            renamed = downloaded.rename(folder / "renamed.txt")
            wait_for(process, selected_db, lambda db: db.execute(
                "SELECT name FROM file_entry WHERE name IN ('downloaded.txt', 'renamed.txt')"
            ).fetchall() == [("renamed.txt",)])
            renamed.unlink()
            wait_for(process, selected_db, lambda db:
                     db.execute("SELECT count(*) FROM file_entry WHERE name = 'renamed.txt'").fetchone() == (0,))
        finally:
            stop(process)
        print("Packaged service indexed a C-drive scope and caught up with creation, rename and deletion.")

        with closing(open_database(selected_db, readonly=True)) as db:
            snapshot_count = db.execute(
                "SELECT count(*) FROM diagnostic_event WHERE json_extract(payload, '$.event') = 'snapshot-complete'"
            ).fetchone()
            snapshot_epoch = db.execute("SELECT epoch FROM scope").fetchone()
        (folder / "created-offline.txt").write_text("synthetic", encoding="utf-8")
        branch = folder / "Offline folder" / "Nested"
        branch.mkdir(parents=True)
        (branch / "nested-offline.txt").write_text("synthetic", encoding="utf-8")
        process = launch(selected_profile)
        try:
            wait_for(process, selected_db, lambda db: db.execute(
                "SELECT count(*) FROM file_entry WHERE name IN ('created-offline.txt', 'nested-offline.txt')"
            ).fetchone() == (2,))
            moved = branch.parent.rename(folder / "Renamed offline folder")
            moved_path = str(moved / "Nested" / "nested-offline.txt")
            wait_for(process, selected_db, lambda db: db.execute(
                "SELECT path FROM file_entry WHERE name = 'nested-offline.txt'"
            ).fetchall() == [(moved_path,)])
            with closing(open_database(selected_db, readonly=True)) as db:
                assert db.execute("SELECT epoch FROM scope").fetchone() == snapshot_epoch
                assert db.execute(
                    "SELECT count(*) FROM diagnostic_event WHERE json_extract(payload, '$.event') = 'snapshot-complete'"
                ).fetchone() == snapshot_count
        finally:
            stop(process)
        print("Packaged app caught up after restart and followed a nested folder rename without a new snapshot.")


if __name__ == "__main__":
    main()
