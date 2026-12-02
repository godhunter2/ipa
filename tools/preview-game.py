"""Preview server: serves the RPG Maker MZ folder exactly like the iOS app does.

- text patches applied on the fly (index.html, js/main.js)
- _patch/images encrypted on the fly into <name>.png_
- correct MIME types (application/wasm is the one that matters)
Run:  python tools/preview-game.py --source "<game folder>" --port 8123
"""
import argparse, json, os, re, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import importlib.util

_spec = importlib.util.spec_from_file_location(
    "packgame", os.path.join(os.path.dirname(os.path.abspath(__file__)), "pack-game.py"))
pk = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pk)

MIME = {
    ".html": "text/html; charset=utf-8", ".js": "application/javascript; charset=utf-8",
    ".json": "application/json; charset=utf-8", ".css": "text/css; charset=utf-8",
    ".wasm": "application/wasm", ".png": "image/png", ".png_": "image/png",
    ".ogg": "audio/ogg", ".ogg_": "audio/ogg", ".m4a": "audio/mp4", ".m4a_": "audio/mp4",
    ".wav": "audio/wav", ".woff": "font/woff", ".woff2": "font/woff2",
    ".ttf": "font/ttf", ".otf": "font/otf", ".jpg": "image/jpeg", ".txt": "text/plain",
}

packer = None
ROOT = None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        if self.path.endswith((".html", ".json", ".js", ".wasm")) or "err" in fmt.lower():
            pass  # quiet

    def do_GET(self):
        path = unquote(urlparse(self.path).path).lstrip("/")
        if not path:
            path = "index.html"
        full = os.path.join(ROOT, path.replace("/", os.sep))

        # 1. _patch art overrides, re-encrypted on the fly
        if path.startswith("img/") and path.endswith("_"):
            plain = os.path.join(ROOT, "_patch", path[:-1].replace("/", os.sep))
            if os.path.isfile(plain):
                data = packer.encrypt(open(plain, "rb").read())
                return self._send(data, "image/png")

        # 2. save files, normalised to real zlib exactly like the IPA
        if path in packer.save_bytes:
            return self._send(packer.save_bytes[path], "application/octet-stream")

        # 3. audio: Ogg transcoded to AAC on the fly, encrypted like the IPA
        if path.startswith("audio/") and (path.endswith(".m4a_") or path.endswith(".m4a")):
            payload = self._audio_payload(path)
            if payload is not None:
                return self._send(payload, "audio/mp4")

        if not os.path.isfile(full):
            self.send_response(404)
            self.end_headers()
            self.wfile.write(b"not found")
            return

        data = open(full, "rb").read()
        # 2. text patches
        arc = path
        if arc.endswith((".html", ".js", ".css", ".json")):
            data, _ = packer.apply_text_patches(arc, data)
        self._send(data, MIME.get(os.path.splitext(path)[1].lower(), "application/octet-stream"))

    def _audio_payload(self, path):
        stem = path[:-1] if path.endswith("_") else path
        stem = stem[: -len(".m4a")]
        for ext in (".ogg_", ".oga_", ".opus_", ".ogg", ".oga", ".opus"):
            src = os.path.join(ROOT, (stem + ext).replace("/", os.sep))
            if not os.path.isfile(src):
                continue
            dest = os.path.join(packer.audio_cache, (stem + ".m4a").replace("/", os.sep))
            fresh = (os.path.isfile(dest) and os.path.getsize(dest) > 0
                     and os.path.getmtime(dest) >= os.path.getmtime(src))
            if not fresh:
                err = packer.transcode_one(src, dest)
                if err:
                    return ("transcode failed: " + err).encode("utf-8")
            data = open(dest, "rb").read()
            return packer.encrypt(data) if packer.enc_audio else data
        return None

    def _send(self, data, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


def main():
    global packer, ROOT
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", required=True)
    ap.add_argument("--port", type=int, default=8123)
    a = ap.parse_args()
    ROOT = os.path.abspath(a.source)
    packer = pk.Packer("unused", ROOT, "unused")
    packer.force_audio_patch = True
    print("serving %s on http://127.0.0.1:%d/" % (ROOT, a.port), flush=True)
    ThreadingHTTPServer(("127.0.0.1", a.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
