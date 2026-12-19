"""Copy autobrr's SQLite database and rewrite the text Postgres refuses.

Usage: sanitize-sqlite.py <src.db> <dst.db>

The copy goes through SQLite's own backup, so it includes anything still in the WAL. In the copy,
text that isn't valid UTF-8 (IRC announces sent in Latin-1, e.g. 0xe9 for "é") is re-read as
Windows-1252, falling back to Latin-1, and NUL characters are dropped.
"""

import sqlite3
import sys


def decode(raw):
    for encoding in ("utf-8", "cp1252"):
        try:
            return raw.decode(encoding)
        except UnicodeDecodeError:
            pass
    return raw.decode("latin-1")


def main(src, dst):
    with sqlite3.connect(src) as source, sqlite3.connect(dst) as copy:
        source.backup(copy)

    db = sqlite3.connect(dst)
    db.text_factory = bytes
    tables = db.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").fetchall()
    fixed = 0
    for (table,) in tables:
        table = table.decode()
        columns = [row[1].decode() for row in db.execute(f'PRAGMA table_info("{table}")').fetchall()]
        for column in columns:
            query = f'SELECT rowid, "{column}" FROM "{table}" WHERE typeof("{column}") = ?'
            for rowid, raw in db.execute(query, ("text",)).fetchall():
                text = decode(raw).replace("\0", "")
                if text.encode("utf-8") != raw:
                    db.execute(f'UPDATE "{table}" SET "{column}" = ? WHERE rowid = ?', (text, rowid))
                    fixed += 1
    db.commit()
    db.close()
    print(f"sanitized {fixed} value(s)")


if __name__ == "__main__":
    main(*sys.argv[1:])
