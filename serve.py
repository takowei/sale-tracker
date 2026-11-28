"""Minimal static server: exposes only the frontend and the two JSON files it reads.

Plain `python3 -m http.server` serves the whole project directory, which would leak
telegram_config.json, secrets files, .git, source and logs. This allowlist keeps the
directory layout (and docker volume mounts) unchanged.
"""

from __future__ import annotations

import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent
ALLOWED_PATHS = frozenset(
    {"/", "/index.html", "/data/all_sale.json", "/data/alerts.json"}
)


class AllowlistHandler(SimpleHTTPRequestHandler):
    def _allowed(self) -> bool:
        return unquote(urlsplit(self.path).path) in ALLOWED_PATHS

    def do_GET(self) -> None:  # noqa: N802 — http.server API
        if self._allowed():
            super().do_GET()
        else:
            self.send_error(404)

    def do_HEAD(self) -> None:  # noqa: N802 — http.server API
        if self._allowed():
            super().do_HEAD()
        else:
            self.send_error(404)


def make_server(port: int, host: str = "0.0.0.0") -> ThreadingHTTPServer:
    handler = partial(AllowlistHandler, directory=str(ROOT))
    return ThreadingHTTPServer((host, port), handler)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--host", default="0.0.0.0")  # container default
    args = parser.parse_args()
    make_server(args.port, args.host).serve_forever()
