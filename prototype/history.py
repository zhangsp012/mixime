"""本地输入历史：每次上屏的结果存进本机的 SQLite，不上传。

用途：
  - 作为上下文：同一个 App / 窗口里最近说过的话，帮模型判断语境
  - 提取高频词：你经常打的英文词、标识符，自动并入词表
"""
from __future__ import annotations

import json
import os
import re
import sqlite3
import time
from collections import Counter
from pathlib import Path

DEFAULT_DB = Path.home() / ".mixime" / "history.db"

# 历史里值得进词表的"像英文名词/标识符"的片段，例如 orders-service、getUserById、deploy.sh
_TOKEN_RE = re.compile(r"[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)*")


class History:
    def __init__(self, path: Path = DEFAULT_DB):
        path = Path(path).expanduser()
        path.parent.mkdir(parents=True, exist_ok=True)
        new = not path.exists()
        self.db = sqlite3.connect(path)
        if new:
            os.chmod(path, 0o600)  # 只有自己能读
        self.db.execute(
            """CREATE TABLE IF NOT EXISTS entries (
                id INTEGER PRIMARY KEY,
                ts REAL NOT NULL,
                app TEXT NOT NULL DEFAULT '',
                window TEXT NOT NULL DEFAULT '',
                raw TEXT NOT NULL,
                text TEXT NOT NULL,
                fixes TEXT NOT NULL DEFAULT '[]',
                model TEXT NOT NULL DEFAULT ''
            )"""
        )
        self.db.execute("CREATE INDEX IF NOT EXISTS entries_app_ts ON entries (app, ts)")
        self.db.commit()

    def add(self, *, app: str, window: str, raw: str, text: str,
            fixes: list[dict] | None = None, model: str = "", ts: float | None = None) -> None:
        self.db.execute(
            "INSERT INTO entries (ts, app, window, raw, text, fixes, model) VALUES (?, ?, ?, ?, ?, ?, ?)",
            (ts or time.time(), app, window, raw, text, json.dumps(fixes or [], ensure_ascii=False), model),
        )
        self.db.commit()

    def recent(self, app: str, window: str = "", minutes: float = 60,
               limit: int = 12, max_chars: int = 800) -> str:
        """同一个 App 里最近的输入，优先同一个窗口（同一个聊天对象 / 同一个文件）。"""
        since = time.time() - minutes * 60
        rows: list[tuple[str]] = []
        if window:
            rows = self.db.execute(
                "SELECT text FROM entries WHERE app = ? AND window = ? AND ts >= ? ORDER BY ts DESC LIMIT ?",
                (app, window, since, limit),
            ).fetchall()
        if not rows:
            rows = self.db.execute(
                "SELECT text FROM entries WHERE app = ? AND ts >= ? ORDER BY ts DESC LIMIT ?",
                (app, since, limit),
            ).fetchall()
        lines = [r[0] for r in reversed(rows)]
        # 超长时丢掉最旧的
        while lines and sum(len(s) + 1 for s in lines) > max_chars:
            lines.pop(0)
        return "\n".join(lines)

    def frequent_terms(self, min_count: int = 3, limit: int = 200) -> list[str]:
        """历史里反复出现的英文词和标识符，按次数从多到少。"""
        counts: Counter[str] = Counter()
        for (text,) in self.db.execute("SELECT text FROM entries"):
            for tok in _TOKEN_RE.findall(text):
                if len(tok) >= 3:
                    counts[tok] += 1
        return [t for t, c in counts.most_common(limit) if c >= min_count]

    def clear(self) -> None:
        self.db.execute("DELETE FROM entries")
        self.db.commit()
