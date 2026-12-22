"""Verify a Body Balance export offline. Optional recovery always creates a new DB."""
import argparse
import getpass
import hashlib
import json
import sqlite3
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


TABLES = {
    "sync_meta", "masters_cache", "services_cache", "clients_cache",
    "appointments_cache", "breaks_cache", "pending_changes", "in_flight_changes",
    "sync_events",
}


def read_backup(path: Path) -> dict:
    """Authenticate the entire envelope before reading any records."""
    blob = path.read_bytes()
    if len(blob) < 48 or blob[:4] != b"BB01":
        raise ValueError("Unknown backup format")
    password = getpass.getpass("Пароль копії: ").encode("utf-8")
    key = hashlib.pbkdf2_hmac("sha256", password, blob[4:20], 600000, 32)
    value = json.loads(AESGCM(key).decrypt(blob[20:32], blob[32:], None))
    if value["format"] != 1 or value["version"] != 4 or set(value["tables"]) != TABLES:
        raise ValueError("Unexpected tables or schema version")
    return value


def rebuild(snapshot: dict, db: sqlite3.Connection) -> None:
    """Reconstruct only ordinary tables and indexes inside a fresh memory DB."""
    db.execute("PRAGMA trusted_schema=OFF")
    db.execute("PRAGMA temp_store=MEMORY")
    with db:
        for item in snapshot["schema"]:
            sql = item["sql"].strip()
            if not sql.upper().startswith(("CREATE TABLE ", "CREATE INDEX ", "CREATE UNIQUE INDEX ")):
                raise ValueError("Unexpected schema")
            db.execute(sql)
        actual = {name for name, in db.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
        )}
        if actual != TABLES:
            raise ValueError("Unexpected schema")
        for table in sorted(TABLES):
            columns = [r[1] for r in db.execute(f"PRAGMA table_info({table})")]
            rows = snapshot["tables"][table]
            if any(set(row) != set(columns) for row in rows):
                raise ValueError("Unexpected columns")
            marks = ",".join("?" for _ in columns)
            db.executemany(f"INSERT INTO {table} VALUES ({marks})",
                           ([row[c] for c in columns] for row in rows))
            if db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] != len(rows):
                raise ValueError("Incomplete table")
        db.execute("PRAGMA user_version=4")
    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise ValueError("Integrity check failed")


def main() -> None:
    """Verify in memory unless an explicit private destination is supplied."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("backup", type=Path)
    parser.add_argument("--recover", type=Path, help="New unencrypted SQLite file outside the repository")
    args = parser.parse_args()
    snapshot = read_backup(args.backup)
    db = sqlite3.connect(":memory:")
    try:
        rebuild(snapshot, db)
        if args.recover:
            if args.recover.resolve().is_relative_to(Path(__file__).resolve().parents[1]):
                parser.error("Choose a private directory outside the checkout")
            args.recover.touch(mode=0o600, exist_ok=False)
            target = sqlite3.connect(args.recover)
            try:
                db.backup(target)
            finally:
                target.close()
        print("Копію перевірено", snapshot["created"])
        for table in sorted(TABLES):
            print(table, len(snapshot["tables"][table]))
    finally:
        db.close()


if __name__ == "__main__":
    try:
        main()
    except InvalidTag:
        raise SystemExit("Неправильний пароль або пошкоджена копія") from None
