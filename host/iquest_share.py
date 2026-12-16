#!/usr/bin/env python3
"""Serve one patched EverQuest Legends folder to iQuest over a trusted LAN."""

import argparse
import hashlib
import hmac
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import stat
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import unicodedata


CHUNK = 1024 * 1024
MAX_MANIFEST = 8 * CHUNK
EXCLUDED_DIRS = {"logs", "screenshots", "crashdumps", "launchpad.libs", "launchpad.cache"}


def private_address(address):
    ip = ipaddress.IPv4Address(address)
    return any(ip in ipaddress.IPv4Network(network) for network in (
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
    ))


def valid_name(name):
    return (bool(name) and not name.startswith(".") and not name.endswith((".", " "))
            and not any(ord(c) < 32 or ord(c) == 127 or c in '/\\:*?"<>|' for c in name))


def excluded_file(name):
    name = name.lower()
    return (name in {"eqclient.ini", "eqlsplayerdata.ini"}
            or (name.startswith("ui_") and name.endswith(".ini"))
            or name.endswith((".log", ".dmp")))


def linked(info):
    # Windows junctions are reparse points, not necessarily reported as symlinks.
    return (stat.S_ISLNK(info.st_mode)
            or bool(getattr(info, "st_file_attributes", 0) & 0x400))


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


@dataclass(frozen=True)
class Entry:
    path: Path
    relative: str
    fingerprint: tuple
    sha256: str


def raise_walk_error(error):
    raise error


def snapshot(root):
    root = root.resolve(strict=True)
    entries = []
    names = set()
    for current, dirs, files in os.walk(root, onerror=raise_walk_error):
        for name in sorted(dirs + files):
            path = Path(current) / name
            info = path.lstat()
            is_dir = name in dirs
            if (name.startswith(".") or linked(info)
                    or (is_dir and name.lower() in EXCLUDED_DIRS)
                    or (not is_dir and (excluded_file(name) or not stat.S_ISREG(info.st_mode)))):
                if is_dir:
                    dirs.remove(name)
                continue
            relative = path.relative_to(root).as_posix()
            key = unicodedata.normalize("NFC", relative).casefold()
            if not valid_name(name) or key in names:
                raise ValueError(f"Invalid or case-conflicting game path: {relative}")
            names.add(key)
            if is_dir:
                continue
            if not path.resolve(strict=True).is_relative_to(root):
                raise ValueError(f"Game file escaped the shared folder: {relative}")
            digest = hashlib.sha256()
            with path.open("rb") as stream:
                if signature(os.fstat(stream.fileno())) != signature(info):
                    raise ValueError(f"Folder changed while scanning: {relative}")
                for block in iter(lambda: stream.read(CHUNK), b""):
                    digest.update(block)
                if signature(os.fstat(stream.fileno())) != signature(info):
                    raise ValueError(f"Folder changed while scanning: {relative}")
            entries.append(Entry(path, relative, signature(info), digest.hexdigest()))
    entries.sort(key=lambda entry: entry.relative)
    if not any(entry.relative.lower() == "eqgame.exe" for entry in entries):
        raise ValueError("Choose the patched EverQuest Legends folder containing eqgame.exe.")
    manifest = json.dumps({"version": 1, "files": [
        {"id": str(i), "path": entry.relative, "size": entry.fingerprint[2], "sha256": entry.sha256}
        for i, entry in enumerate(entries)
    ]}, separators=(",", ":")).encode("utf-8")
    if len(manifest) > MAX_MANIFEST:
        raise ValueError("Game manifest exceeds the supported size.")
    return root, manifest, {str(i): entry for i, entry in enumerate(entries)}


def create_server(bind, port, root, token):
    root, manifest, entries = snapshot(root)

    class Handler(BaseHTTPRequestHandler):
        def setup(self):
            self.request.settimeout(30)
            super().setup()

        def log_message(self, *_):
            # Keep tokens and untrusted request data out of terminal output.
            pass

        def send_payload_headers(self, content_type, length):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()

        def do_GET(self):
            authorization = self.headers.get("Authorization", "").encode("utf-8")
            if not hmac.compare_digest(authorization, f"Bearer {token}".encode("ascii")):
                self.send_error(401)
                return
            if self.path == "/v1/manifest":
                self.headers_for_manifest()
                return
            match = re.fullmatch(r"/v1/files/([0-9]+)", self.path)
            entry = entries.get(match.group(1)) if match else None
            if entry is None:
                self.send_error(404)
                return
            try:
                if (entry.path.resolve(strict=True) != entry.path
                        or not entry.path.is_relative_to(root)
                        or linked(entry.path.lstat())):
                    raise OSError("path changed")
                stream = entry.path.open("rb")
                if signature(os.fstat(stream.fileno())) != entry.fingerprint:
                    stream.close()
                    raise OSError("file changed")
            except OSError:
                self.send_error(409, "Game files changed; restart iQuest Share")
                return
            with stream:
                try:
                    self.send_payload_headers("application/octet-stream", entry.fingerprint[2])
                    remaining = entry.fingerprint[2]
                    while remaining:
                        block = stream.read(min(CHUNK, remaining))
                        if not block:
                            break
                        self.wfile.write(block)
                        remaining -= len(block)
                except (ConnectionError, TimeoutError):
                    pass

        def headers_for_manifest(self):
            try:
                self.send_payload_headers("application/json", len(manifest))
                self.wfile.write(manifest)
            except (ConnectionError, TimeoutError):
                pass

    return ThreadingHTTPServer((bind, port), Handler), hashlib.sha256(manifest).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="patched game directory (contains eqgame.exe)")
    parser.add_argument("--bind", required=True, help="this computer's private LAN IPv4 address")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    try:
        if not private_address(args.bind):
            raise ValueError("--bind must be an explicit private IPv4 address")
        if not 0 <= args.port <= 65535:
            raise ValueError("--port must be between 0 and 65535")
        token = secrets.token_urlsafe(24)
        print("Reading game files and building the update manifest…", flush=True)
        server, fingerprint = create_server(args.bind, args.port, args.folder, token)
    except (OSError, ValueError) as error:
        parser.exit(1, f"iQuest Share: {error}\n")
    print(f"iQuest: http://{args.bind}:{server.server_port}\n"
          f"Pairing code: {token}.{fingerprint}\n"
          "Keep this window open during sync. Press Ctrl+C to stop.", flush=True)
    with server:
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
