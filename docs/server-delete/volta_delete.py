#!/usr/bin/env python3
"""Delete helper for Volta.

Navidrome never deletes files and Antra only adds them, so this tiny service
does the one thing neither can: remove one audio file from the music folder
when Volta asks. Python standard library only.

Settings come from the environment:

  VOLTA_MUSIC_ROOT   the music folder (required), e.g. /srv/music
  VOLTA_TRASH        if set, files are moved here instead of being unlinked
  VOLTA_PORT         default 5051
  VOLTA_BIND         default 127.0.0.1 (leave it: the tunnel is the way in)
  VOLTA_PREFIX       default /volta-delete (the path the tunnel routes here)

Endpoints (all under the prefix):

  GET  /health            {"ok": true, "root": "...", "files": 1234}
  GET  /library?size=N    {"files": [{"path": "Artist/Album/01 Song.flac", "size": N}]}
  POST /delete            body {"path": "...", "size": N} -> {"deleted": true, ...}

It has no login of its own. Bind it to 127.0.0.1 and publish it only through
the Cloudflare tunnel, behind the same Access application as Antra.
"""

import json
import os
import shutil
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

AUDIO = {".flac", ".mp3", ".m4a", ".aac", ".ogg", ".opus", ".wav", ".aiff", ".aif", ".alac", ".wma", ".ape", ".wv", ".dsf"}
SIDECARS = {".lrc"}

ROOT = os.path.realpath(os.environ.get("VOLTA_MUSIC_ROOT", ""))
TRASH = os.environ.get("VOLTA_TRASH", "").strip()
PREFIX = "/" + os.environ.get("VOLTA_PREFIX", "/volta-delete").strip("/")
if PREFIX == "/":
    PREFIX = ""


class Refused(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def audio_files():
    """Yields (relative path, size) for every audio file under the root."""
    for folder, _dirs, names in os.walk(ROOT, followlinks=False):
        for name in names:
            if os.path.splitext(name)[1].lower() not in AUDIO:
                continue
            full = os.path.join(folder, name)
            try:
                if os.path.islink(full):
                    continue
                size = os.path.getsize(full)
            except OSError:
                continue
            yield os.path.relpath(full, ROOT), size


def resolve(rel):
    """Turns a path from the client into a real file inside the root, or refuses."""
    if not isinstance(rel, str) or not rel or "\x00" in rel:
        raise Refused(400, "path is missing")
    if os.path.isabs(rel) or rel.startswith("~"):
        raise Refused(400, "path must be relative to the music folder")
    parts = rel.replace("\\", "/").split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise Refused(400, "path may not contain empty, '.' or '..' parts")
    joined = os.path.join(ROOT, *parts)
    if os.path.islink(joined):
        raise Refused(400, "symlinks are not deleted")
    full = os.path.realpath(joined)
    if os.path.commonpath([full, ROOT]) != ROOT or full == ROOT:
        raise Refused(400, "path is outside the music folder")
    if not os.path.isfile(full):
        raise Refused(404, "no such file")
    if os.path.splitext(full)[1].lower() not in AUDIO:
        raise Refused(400, "not an audio file")
    return full


def delete(rel, size):
    full = resolve(rel)
    actual = os.path.getsize(full)
    if not isinstance(size, int) or isinstance(size, bool) or size != actual:
        raise Refused(409, "size does not match the file on disk (%d bytes)" % actual)

    targets = [full]
    stem = os.path.splitext(full)[0]
    for ext in SIDECARS:
        if os.path.isfile(stem + ext) and not os.path.islink(stem + ext):
            targets.append(stem + ext)

    for target in targets:
        if TRASH:
            dest = os.path.join(TRASH, time.strftime("%Y%m%d-%H%M%S"), os.path.relpath(target, ROOT))
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            shutil.move(target, dest)
        else:
            os.remove(target)

    # Tidy folders that are now empty, never the root itself.
    folder = os.path.dirname(full)
    while folder != ROOT and os.path.commonpath([folder, ROOT]) == ROOT:
        try:
            os.rmdir(folder)
        except OSError:
            break
        folder = os.path.dirname(folder)

    print("deleted %s (%d bytes)%s" % (rel, actual, " -> trash" if TRASH else ""), flush=True)
    return {"deleted": True, "path": rel, "size": actual, "trashed": bool(TRASH)}


class Handler(BaseHTTPRequestHandler):
    server_version = "volta-delete/1"

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def route(self):
        path = urlparse(self.path).path.rstrip("/")
        if PREFIX and not (path == PREFIX or path.startswith(PREFIX + "/")):
            return None
        return path[len(PREFIX):] or "/"

    def do_GET(self):
        try:
            route = self.route()
            if route == "/health":
                self.reply(200, {"ok": True, "root": ROOT, "files": sum(1 for _ in audio_files())})
            elif route == "/library":
                raw = parse_qs(urlparse(self.path).query).get("size", [""])[0]
                if not raw.isdigit():
                    raise Refused(400, "size is required: /library?size=<bytes>")
                want = int(raw)
                files = [{"path": p, "size": s} for p, s in audio_files() if s == want]
                self.reply(200, {"files": files})
            else:
                self.reply(404, {"error": "not found"})
        except Refused as refused:
            self.reply(refused.status, {"error": refused.message})

    def do_POST(self):
        try:
            if self.route() != "/delete":
                self.reply(404, {"error": "not found"})
                return
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > 65536:
                raise Refused(400, "body is missing or too large")
            try:
                body = json.loads(self.rfile.read(length))
            except ValueError:
                raise Refused(400, "body is not JSON")
            if not isinstance(body, dict):
                raise Refused(400, "body must be an object")
            self.reply(200, delete(body.get("path"), body.get("size")))
        except Refused as refused:
            self.reply(refused.status, {"error": refused.message})
        except OSError as error:
            self.reply(500, {"error": "could not delete: %s" % error.strerror})

    def log_message(self, fmt, *args):
        pass


def main():
    if not os.environ.get("VOLTA_MUSIC_ROOT") or not os.path.isdir(ROOT):
        sys.exit("Set VOLTA_MUSIC_ROOT to the music folder.")
    if TRASH and os.path.commonpath([os.path.realpath(TRASH), ROOT]) == ROOT:
        sys.exit("VOLTA_TRASH must be outside the music folder, or Navidrome will index it.")
    bind = os.environ.get("VOLTA_BIND", "127.0.0.1")
    port = int(os.environ.get("VOLTA_PORT", "5051"))
    print("volta-delete on %s:%d%s, root %s" % (bind, port, PREFIX, ROOT), flush=True)
    ThreadingHTTPServer((bind, port), Handler).serve_forever()


if __name__ == "__main__":
    main()
