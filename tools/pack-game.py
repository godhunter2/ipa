#!/usr/bin/env python3
"""Pack an RPG Maker MZ game folder into an unsigned iOS .ipa shell.

The shell IPA (Payload/<App>.app with the compiled binary) comes from GitHub
Actions. This script streams the game files straight out of the source folder
into that shell, so no 1.5 GB staging copy is needed.

What it handles that a plain zip does not:

  * RPG Maker MZ encrypted assets - the engine fetches ``<file>.png_`` and
    decrypts it in JavaScript with the key from data/System.json, so the
    encrypted files are copied verbatim.
  * A ``_patch/`` folder of plain PNG replacements - those are re-encrypted on
    the fly into the matching ``img/pictures/<name>.png_`` entry.
  * Audio - Ogg / MP3 / WAV tracks are transcoded to AAC (``.m4a``) with ffmpeg.
    iOS cannot decode Ogg Vorbis before Safari 18.4, and RPG Maker throws on the
    first audio buffer that fails, so the shipped format has to be AAC.
  * Existing PC save files - ``save/*.rmmzsave`` is bundled and StorageManager
    is patched to read them from the app until a slot is overwritten/deleted.
    On iOS the engine writes saves to IndexedDB (localforage), so without this
    patch the files in save/ would simply be ignored.
  * Two iOS patches (Effekseer boot fallback, viewport / safe-area CSS) applied
    in memory, so the game folder is never modified.
  * NW.js / Chromium payload (Game.exe, nw.dll, *.pak, swiftshader, locales)
    is skipped - it is not game content.

Usage:
    python tools/pack-game.py --shell MotherAlicia-shell.ipa \
        --source "C:\\Games\\RJ01355493" --out MotherAlicia.ipa
"""

import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime

# ---------------------------------------------------------------------------
# RPG Maker MV/MZ "encrypted" asset: 16-byte header + body, where the first
# 16 bytes of the body are XOR-ed with the 16 key bytes.
# ---------------------------------------------------------------------------
RPGM_HEADER = bytes([0x52, 0x50, 0x47, 0x4D, 0x56, 0, 0, 0, 0, 3, 1, 0, 0, 0, 0, 0])

GAME_DIRS = ["css", "js", "data", "img", "audio", "effects", "fonts", "icon", "save"]
GAME_ROOT_FILES = ["index.html", "credits.html"]
SKIP_EXT = (".exe", ".dll", ".pak", ".bat", ".sh", ".dat", ".bin", ".log", ".bak")

# Already-compressed media: store instead of deflate (much faster, ~same size).
STORE_EXT = (".png_", ".png", ".ogg_", ".ogg", ".m4a", ".m4a_", ".wav", ".mp3",
             ".woff", ".woff2", ".ttf", ".otf", ".wasm", ".jpg", ".rmmzsave")

EFFEKSEER_PATCH = (
    "js/main.js",
    r'onEffekseerError\(\)\s*\{\s*this\.printError\("Failed to load",\s*effekseerWasmUrl\);\s*\}',
    """onEffekseerError() {
        // [iOS] A WASM / MIME problem must never block the boot sequence:
        // SceneManager.run() is normally only called from onEffekseerLoad().
        console.warn("[ios] Effekseer runtime unavailable - booting without effects.");
        this.eraseLoadingSpinner();
        SceneManager.run(Scene_Boot);
    }""",
    "[ios] Effekseer",
)

VIEWPORT_PATCH = (
    "index.html",
    r'<meta name="viewport" content="user-scalable=no">',
    '<meta name="viewport" content="width=device-width, initial-scale=1, '
    'maximum-scale=1, user-scalable=no, viewport-fit=cover, shrink-to-fit=no">',
    "viewport-fit=cover",
)

# Audio formats the WebView can decode. Everything else is transcoded, because
# the patched AudioManager asks for one extension only (".m4a"): Ogg Vorbis
# only works on Safari 18.4+, and this game ships nothing but .ogg.
AUDIO_NATIVE_EXT = (".m4a", ".aac")

AUDIO_EXT_PATCH = (
    "js/rmmz_managers.js",
    r'AudioManager\.audioFileExt = function\(\) \{\s*return "\.ogg";\s*\};',
    """AudioManager.audioFileExt = function() {
    // [iOS] AAC inside .m4a is the one format every supported iOS version
    // decodes natively; the shipped Ogg files were transcoded to it.
    return ".m4a";
};""",
    "[iOS] AAC",
)

# A single undecodable file must never stop the game loop.
AUDIO_ERROR_PATCH = (
    "js/rmmz_managers.js",
    r'AudioManager\.throwLoadError = function\(webAudio\) \{\s*'
    r'const retry = webAudio\.retry\.bind\(webAudio\);\s*'
    r'throw \["LoadError", webAudio\.url, retry\];\s*\};',
    """AudioManager.throwLoadError = function(webAudio) {
    // [iOS] checkErrors() runs every frame, so throwing here would end the
    // whole game because of one missing effect track. Log and move on.
    console.warn("[ios] audio failed to load:", webAudio.url);
    webAudio._hasError = false;
};""",
    "[ios] audio failed",
)

# Replaces loadFromForage / forageExists / removeForage in one go.
SAVE_PATCH_RE = (
    r"StorageManager\.loadFromForage = function\(saveName\) \{.*?"
    r"StorageManager\.removeForage = function\(saveName\) \{\s*"
    r"const key = this\.forageKey\(saveName\);\s*"
    r"return localforage\.removeItem\(key\)\.then\(\(\) => this\.updateForageKeys\(\)\);\s*\};"
)

SAVE_PATCH_JS = """StorageManager.loadFromForage = function(saveName) {
    const key = this.forageKey(saveName);
    return localforage.getItem(key).then(zip => {
        if (zip) {
            return zip;
        }
        return this.loadFromBundle(saveName);
    });
};

// [iOS] Saves copied into the app (web/save/*.rmmzsave from the PC version).
// They are read until the player overwrites or deletes that slot; from then on
// IndexedDB is authoritative, exactly like a browser build.
StorageManager.loadFromBundle = function(saveName) {
    if (!this.hasBundleSave(saveName)) {
        return Promise.resolve(null);
    }
    const preloaded = window.__iosSaveData || {};
    if (preloaded[saveName]) {
        return Promise.resolve(preloaded[saveName]);
    }
    return fetch("save/" + saveName + ".rmmzsave")
        .then(response => (response.ok ? response.arrayBuffer() : null))
        .then(buffer => (buffer ? new Uint8Array(buffer) : null))
        .catch(() => null);
};

StorageManager.hasBundleSave = function(saveName) {
    const names = window.__iosSaveFiles || [];
    return names.indexOf(saveName) >= 0 && !this.isBundleSaveDeleted(saveName);
};

StorageManager.isBundleSaveDeleted = function(saveName) {
    try {
        const deleted = JSON.parse(localStorage.getItem("ios.deletedSaves") || "[]");
        return deleted.indexOf(saveName) >= 0;
    } catch (e) {
        return false;
    }
};

StorageManager.forageExists = function(saveName) {
    const key = this.forageKey(saveName);
    return this._forageKeys.indexOf(key) >= 0 || this.hasBundleSave(saveName);
};

StorageManager.removeForage = function(saveName) {
    const key = this.forageKey(saveName);
    if (this.hasBundleSave(saveName)) {
        try {
            const deleted = JSON.parse(localStorage.getItem("ios.deletedSaves") || "[]");
            if (deleted.indexOf(saveName) < 0) {
                deleted.push(saveName);
            }
            localStorage.setItem("ios.deletedSaves", JSON.stringify(deleted));
        } catch (e) {
            // quota / private mode: the slot simply reappears next launch
        }
    }
    return localforage.removeItem(key).then(() => this.updateForageKeys());
};"""


def mb(n):
    return "%.0f MB" % (n / 1048576.0)


class Packer:
    def __init__(self, shell, source, out, app_name=None, patch_dir="_patch",
                 with_saves=True, audio_bitrate="128k", audio_cache=None,
                 ffmpeg=None, transcode_audio=True):
        self.shell = shell
        self.source = os.path.abspath(source)
        self.out = out
        self.patch_dir = os.path.join(self.source, patch_dir)
        self.app_name = app_name
        self.with_saves = with_saves

        self.audio_bitrate = audio_bitrate
        self.transcode_audio = transcode_audio
        self.ffmpeg = ffmpeg or shutil.which("ffmpeg")
        cache_root = audio_cache or os.path.join(tempfile.gettempdir(), "rpgmz-ios-audio")
        # Cache keyed by source folder + bitrate so repeated packs are instant.
        digest = hashlib.sha1(self.source.lower().encode("utf-8")).hexdigest()[:10]
        folder = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(self.source)) or "game"
        self.audio_cache = os.path.join(cache_root, "%s-%s" % (folder, digest), audio_bitrate)
        self.audio_map = {}      # arcname -> cached .m4a on disk
        self.audio_arcs = set()  # arcnames that still have to be encrypted
        self.force_audio_patch = False  # preview server: patch even without a plan

        data_dir = os.path.join(self.source, "data")
        system_json = os.path.join(data_dir, "System.json")
        if not os.path.isfile(system_json):
            raise SystemExit("Not an RPG Maker MZ folder (no data/System.json): %s" % source)
        with open(system_json, encoding="utf-8") as fh:
            self.system = json.load(fh)
        self.key = bytes.fromhex(self.system.get("encryptionKey", "") or "00" * 16)
        self.enc_images = bool(self.system.get("hasEncryptedImages"))
        self.enc_audio = bool(self.system.get("hasEncryptedAudio"))
        self.save_bytes = {}
        self.save_modes = {}
        self.save_names = self.collect_saves() if with_saves else []

    # -- crypto -------------------------------------------------------------
    def encrypt(self, plain):
        body = bytearray(plain)
        for i in range(16):
            body[i] ^= self.key[i]
        return RPGM_HEADER + bytes(body)

    # -- save files ---------------------------------------------------------
    def collect_saves(self):
        """Loads save/*.rmmzsave and normalises them to real zlib bytes.

        RPG Maker on desktop writes `pako.deflate(json, {to: "string"})` through
        `fs.writeFileSync(path, string)`, so the file on disk is the UTF-8
        encoding of the binary string - *not* a zlib stream. A browser build
        expects the binary string, so storing plain bytes would make inflate
        fail. Converting back to real zlib keeps everything unambiguous and
        pako accepts a Uint8Array just as happily.
        """
        save_dir = os.path.join(self.source, "save")
        names = []
        if not os.path.isdir(save_dir):
            return names
        for name in sorted(os.listdir(save_dir)):
            if not name.endswith(".rmmzsave") or not os.path.isfile(os.path.join(save_dir, name)):
                continue
            raw = open(os.path.join(save_dir, name), "rb").read()
            try:
                zlib.decompress(raw)
                data, mode = raw, "zlib"
            except zlib.error:
                try:
                    candidate = raw.decode("utf-8").encode("latin-1")
                    zlib.decompress(candidate)
                    data, mode = candidate, "utf8-wrapped"
                except (UnicodeDecodeError, UnicodeEncodeError, zlib.error) as exc:
                    raise SystemExit("Unreadable save file %s: %s" % (name, exc))
            self.save_bytes["web/save/" + name] = data
            self.save_modes[name] = mode
            names.append(name[: -len(".rmmzsave")])
        return names

    # -- audio --------------------------------------------------------------
    def decrypt_file(self, path):
        """Returns the plain payload of an encrypted RPG Maker asset."""
        with open(path, "rb") as fh:
            raw = fh.read()
        if raw[:16] != RPGM_HEADER:
            return raw
        body = bytearray(raw[16:])
        for i in range(16):
            body[i] ^= self.key[i]
        return bytes(body)

    def audio_arc(self, rel):
        """audio/bgm/x.ogg_ -> web/audio/bgm/x.m4a_"""
        base = rel[:-1] if rel.endswith("_") else rel
        base = os.path.splitext(base)[0]
        return "web/" + base + ".m4a" + ("_" if self.enc_audio else "")

    def prepare_audio(self, jobs):
        """Transcodes Ogg/Opus tracks to AAC once, into a reusable cache."""
        if not jobs:
            return
        if not self.ffmpeg:
            raise SystemExit(
                "This game ships audio in a format iOS cannot decode (Ogg/MP3/"
                "WAV are being normalised to AAC).\nInstall ffmpeg, e.g.\n"
                "  winget install Gyan.FFmpeg\n"
                "or pass --keep-ogg to ship the original files anyway.")

        todo = []
        reused = 0
        for arc, src in jobs:
            rel = arc[len("web/"):]
            if rel.endswith("_"):
                rel = rel[:-1]
            dest = os.path.join(self.audio_cache, rel.replace("/", os.sep))
            self.audio_map[arc] = dest
            if (os.path.isfile(dest) and os.path.getsize(dest) > 0
                    and os.path.getmtime(dest) >= os.path.getmtime(src)):
                reused += 1
            else:
                todo.append((src, dest, arc))

        print("  audio -> AAC   : %d tracks (%d cached, %d to convert, %s)"
              % (len(jobs), reused, len(todo), self.audio_bitrate))
        if not todo:
            return

        workers = min(8, max(2, (os.cpu_count() or 4)))
        failures = []
        done = 0
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = {pool.submit(self.transcode_one, src, dest): arc
                       for src, dest, arc in todo}
            for fut in as_completed(futures):
                arc = futures[fut]
                err = fut.result()
                done += 1
                if err:
                    failures.append((arc, err))
                elif done % 100 == 0 or done == len(todo):
                    print("    %d / %d converted" % (done, len(todo)))
                    sys.stdout.flush()

        if failures:
            for arc, err in failures[:5]:
                print("   FAILED %s: %s" % (arc, err))
            raise SystemExit("%d audio files could not be converted" % len(failures))

    def transcode_one(self, src, dest):
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        tmp = dest + ".part"
        cmd = [self.ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
               "-threads", "1", "-i", "pipe:0", "-vn", "-map_metadata", "-1",
               "-c:a", "aac", "-b:a", self.audio_bitrate,
               "-movflags", "+faststart", "-f", "mp4", tmp]
        try:
            proc = subprocess.run(cmd, input=self.decrypt_file(src),
                                  stdout=subprocess.DEVNULL,
                                  stderr=subprocess.PIPE, timeout=600)
        except (OSError, subprocess.SubprocessError) as exc:
            return str(exc)
        if proc.returncode != 0 or not os.path.isfile(tmp) or os.path.getsize(tmp) == 0:
            lines = proc.stderr.decode("utf-8", "replace").strip().splitlines()
            return lines[-1] if lines else "ffmpeg exit code %d" % proc.returncode
        os.replace(tmp, dest)
        return None

    # -- patch dir ----------------------------------------------------------
    def patched_images(self):
        """Returns {arcname: source_path} for re-encrypted _patch images."""
        result = {}
        root = self.patch_dir
        if not os.path.isdir(root):
            return result
        for dirpath, _, files in os.walk(root):
            for name in files:
                src = os.path.join(dirpath, name)
                rel = os.path.relpath(src, root).replace("\\", "/")
                if not rel.lower().startswith("img/") or not name.lower().endswith(".png"):
                    print("  warning: ignoring unexpected patch file %s" % rel)
                    continue
                # The engine asks for "<name>.png_"
                result["web/" + rel + "_"] = src
        return result

    # -- html head ----------------------------------------------------------
    def head_block(self):
        names = json.dumps(self.save_names)
        payload = ",\n            ".join(
            '%s: "%s"' % (json.dumps(n), base64.b64encode(
                self.save_bytes["web/save/" + n + ".rmmzsave"]).decode("ascii"))
            for n in self.save_names)
        return """    <style id="ios-shell">
        html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            overflow: hidden;
            background: #000;
            -webkit-user-select: none;
            -webkit-touch-callout: none;
            -webkit-tap-highlight-color: transparent;
            overscroll-behavior: none;
        }
        canvas { image-rendering: auto; }
    </style>
    <script id="ios-saves">
        // [iOS] Save slots copied from the PC version are embedded here as
        // base64 so they exist before the engine boots: the title screen then
        // shows them on the very first launch, with no fetch race.
        window.__iosSaveFiles = @@SAVES@@;
        window.__iosSaveData = (function () {
            var raw = {
            @@DATA@@
            };
            var out = {};
            for (var key in raw) {
                var bin = atob(raw[key]);
                var bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) {
                    bytes[i] = bin.charCodeAt(i);
                }
                out[key] = bytes;
            }
            return out;
        })();
    </script>
</head>""".replace("@@SAVES@@", names).replace("@@DATA@@", payload)
    # -- text patches -------------------------------------------------------
    def text_patches(self):
        patches = [EFFEKSEER_PATCH, VIEWPORT_PATCH]
        patches.append(("index.html", r"</head>", self.head_block, 'id="ios-shell"'))
        if self.save_names:
            patches.append(("js/rmmz_managers.js", SAVE_PATCH_RE, SAVE_PATCH_JS,
                            "loadFromBundle"))
        if self.audio_arcs or self.force_audio_patch:
            patches.append(AUDIO_EXT_PATCH)
            patches.append(AUDIO_ERROR_PATCH)
        return patches

    def apply_text_patches(self, arcname, data):
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            return data, []
        applied = []
        for target, pattern, replacement, marker in self.text_patches():
            if target != arcname:
                continue
            if marker in text:
                applied.append(target + " (already patched)")
                continue
            repl = replacement() if callable(replacement) else replacement
            new_text, count = re.subn(pattern, lambda _m: repl, text, count=1, flags=re.S)
            if count == 0:
                raise SystemExit("Patch for %s did not match - game version changed?" % target)
            text = new_text
            applied.append(target)
        return text.encode("utf-8"), applied

    # -- shell --------------------------------------------------------------
    def read_shell(self):
        zin = zipfile.ZipFile(self.shell)
        names = zin.namelist()
        apps = sorted({n.split("/")[1] for n in names
                       if n.startswith("Payload/") and len(n.split("/")) > 1
                       and n.split("/")[1]})
        if len(apps) != 1:
            raise SystemExit("Shell IPA must contain exactly one .app, found: %s" % apps)
        app = apps[0]
        if not app.endswith(".app"):
            raise SystemExit("Unexpected Payload entry: %s" % app)
        if self.app_name and self.app_name + ".app" != app:
            print("  note: shell app is %s (requested %s.app)" % (app, self.app_name))
        self.app = app
        prefix = "Payload/%s/" % app
        entries = [(i, zin.read(i.filename)) for i in zin.infolist() if not i.is_dir()]
        zin.close()
        return prefix, entries

    # -- main ---------------------------------------------------------------
    def run(self, dry_run=False):
        prefix, shell_entries = self.read_shell()
        patched = self.patched_images()
        print("  shell app      : %s" % self.app)
        print("  encrypted      : images=%s audio=%s" % (self.enc_images, self.enc_audio))
        print("  _patch images  : %d" % len(patched))
        print("  saves bundled  : %d (%s)"
              % (len(self.save_names), ", ".join(self.save_names) if self.save_names else "none"))
        for name in self.save_names:
            print("    %-18s %s" % (name, self.save_modes.get(name + ".rmmzsave", "?")))

        plan = []
        audio_jobs = []
        handled_patch = set(patched)
        skipped = []
        for d in GAME_DIRS:
            root = os.path.join(self.source, d)
            if not os.path.isdir(root):
                continue
            for dirpath, _, files in os.walk(root):
                for name in files:
                    full = os.path.join(dirpath, name)
                    rel = os.path.relpath(full, self.source).replace("\\", "/")
                    arc = "web/" + rel
                    if arc in handled_patch:
                        continue  # replaced by an encrypted _patch image
                    if d == "save" and not name.endswith(".rmmzsave"):
                        skipped.append(rel)
                        continue
                    if name.lower().endswith(SKIP_EXT):
                        skipped.append(rel)
                        continue
                    if d == "audio" and self.transcode_audio:
                        # audioFileExt() is patched to ".m4a", so every track
                        # has to end up in that container.
                        stem = name[:-1] if name.endswith("_") else name
                        ext = os.path.splitext(stem)[1].lower()
                        if ext and ext not in AUDIO_NATIVE_EXT:
                            audio_jobs.append((self.audio_arc(rel), full))
                            continue
                    plan.append((arc, full))
        for name in GAME_ROOT_FILES:
            full = os.path.join(self.source, name)
            if os.path.isfile(full):
                plan.append(("web/" + name, full))
        plan.extend((arc, src) for arc, src in sorted(patched.items()))

        if dry_run:
            total = sum(os.path.getsize(p) for _, p in plan)
            print("  audio -> AAC   : %d tracks would be converted to %s"
                  % (len(audio_jobs), self.audio_bitrate))
            print("  files          : %d (%s)" % (len(plan), mb(total)))
            return

        if audio_jobs:
            self.prepare_audio(audio_jobs)
            self.audio_arcs = {arc for arc, _ in audio_jobs}
            plan.extend((arc, self.audio_map[arc]) for arc, _ in audio_jobs)

        if os.path.exists(self.out):
            os.remove(self.out)

        written = 0
        legacy_web = 0
        with zipfile.ZipFile(self.out, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
            # 1. Shell entries (binary, executable, Info.plist, Assets.car ...).
            for info, data in shell_entries:
                if info.filename.startswith(prefix + "web/"):
                    legacy_web += 1
                    continue  # CI placeholder, replaced by the real assets
                zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
                zi.external_attr = info.external_attr
                zi.compress_type = zipfile.ZIP_DEFLATED
                zout.writestr(zi, data, compresslevel=6)

            # 2. Game files, streamed from disk.
            for arc, src in plan:
                ext = os.path.splitext(src)[1].lower()
                if arc.endswith("_") and ext == ".png":
                    ext = ".png_"
                if ext in STORE_EXT:
                    ctype, level = zipfile.ZIP_STORED, None
                else:
                    ctype, level = zipfile.ZIP_DEFLATED, 1

                if arc in self.save_bytes:
                    data = self.save_bytes[arc]
                elif arc in self.audio_map:
                    with open(self.audio_map[arc], "rb") as fh:
                        data = fh.read()
                else:
                    with open(src, "rb") as fh:
                        data = fh.read()
                if arc.endswith((".html", ".js", ".css", ".json")):
                    data, applied = self.apply_text_patches(arc[len("web/"):], data)
                    for a in applied:
                        print("  patched        : %s" % a)
                elif arc in patched or (arc in self.audio_arcs and self.enc_audio):
                    data = self.encrypt(data)

                mtime = datetime.fromtimestamp(os.path.getmtime(src)).timetuple()[:6]
                zi = zipfile.ZipInfo("Payload/%s/%s" % (self.app, arc), date_time=mtime)
                zi.external_attr = (0o644 & 0xFFFF) << 16
                zi.compress_type = ctype
                if level is None:
                    zout.writestr(zi, data)
                else:
                    zout.writestr(zi, data, compresslevel=level)

                written += 1
                if written % 500 == 0:
                    print("    %d / %d files" % (written, len(plan)))

        print("  wrote          : %d game files (%d shell entries, dropped %d stub web files)"
              % (written, len(shell_entries), legacy_web))
        if skipped:
            print("  skipped        : %d non-game files" % len(skipped))
        self.verify(plan, dict(plan), set(patched))

    # -- verify -------------------------------------------------------------
    def verify(self, plan, plan_map, patch_arcs):
        print("  verifying ...")
        z = zipfile.ZipFile(self.out)
        try:
            names = z.namelist()
            if len(names) != len(set(names)):
                raise SystemExit("duplicate entries in output IPA")
            if any("\\" in n for n in names):
                raise SystemExit("backslash in entry name (not a valid IPA)")
            required = [
                "Payload/%s/Info.plist" % self.app,
                "Payload/%s/%s" % (self.app, self.app[:-4]),
                "Payload/%s/web/index.html" % self.app,
                "Payload/%s/web/js/main.js" % self.app,
                "Payload/%s/web/data/System.json" % self.app,
            ]
            if os.path.isfile(os.path.join(self.source, "js", "libs", "effekseer.wasm")):
                required.append("Payload/%s/web/js/libs/effekseer.wasm" % self.app)
            required.extend("Payload/%s/web/save/%s.rmmzsave" % (self.app, n)
                            for n in self.save_names)
            missing = [r for r in required if r not in names]
            if missing:
                raise SystemExit("missing entries: %s" % missing)

            html = z.read("Payload/%s/web/index.html" % self.app).decode("utf-8")
            if 'id="ios-shell"' not in html or "viewport-fit=cover" not in html:
                raise SystemExit("index.html patches were not applied")
            if self.save_names and "__iosSaveFiles" not in html:
                raise SystemExit("save preload script missing from index.html")

            if self.save_names:
                managers = z.read("Payload/%s/web/js/rmmz_managers.js" % self.app).decode("utf-8")
                if "loadFromBundle" not in managers:
                    raise SystemExit("StorageManager save patch was not applied")
                # every bundled save must really be deflate data
                import zlib
                for n in self.save_names:
                    raw = z.read("Payload/%s/web/save/%s.rmmzsave" % (self.app, n))
                    try:
                        json.loads(zlib.decompress(raw).decode("utf-8"))
                    except Exception as exc:
                        raise SystemExit("save %s is not valid deflate JSON: %s" % (n, exc))

            # Spot-check that re-encrypted art decrypts back to the source PNG.
            art = sorted(patch_arcs)
            for arc in art[:3]:
                src = plan_map[arc]
                raw = z.read("Payload/%s/%s" % (self.app, arc))
                if raw[:16] != RPGM_HEADER:
                    raise SystemExit("patched image has no RPGMV header: %s" % arc)
                body = bytearray(raw[16:])
                for i in range(16):
                    body[i] ^= self.key[i]
                if bytes(body) != open(src, "rb").read():
                    raise SystemExit("patched image failed round-trip: %s" % arc)

            # Transcoded audio: real MP4/AAC behind the RPGMV header.
            if self.audio_arcs:
                managers = z.read("Payload/%s/web/js/rmmz_managers.js" % self.app).decode("utf-8")
                if 'return ".m4a";' not in managers or "[iOS] AAC" not in managers:
                    raise SystemExit("AudioManager.audioFileExt patch was not applied")
                if "[ios] audio failed" not in managers:
                    raise SystemExit("non-fatal audio error patch was not applied")
                audio = sorted(self.audio_arcs)
                for arc in audio[:2]:
                    raw = z.read("Payload/%s/%s" % (self.app, arc))
                    if raw[:16] != RPGM_HEADER:
                        raise SystemExit("audio entry has no RPGMV header: %s" % arc)
                    body = bytearray(raw[16:])
                    for i in range(16):
                        body[i] ^= self.key[i]
                    if bytes(body[4:8]) != b"ftyp":
                        raise SystemExit("audio entry is not an MP4/AAC file: %s" % arc)
                if not any(n.endswith((".m4a", ".m4a_")) for n in names):
                    raise SystemExit("no .m4a audio entries in output")

            print("  structure      : ok (%d files, %d art entries spot-checked, "
                  "%d audio tracks, %d saves)"
                  % (len(plan), min(3, len(art)), len(self.audio_arcs), len(self.save_names)))
        finally:
            z.close()

        size = os.path.getsize(self.out)
        print("")
        print("=== done ===")
        print("  IPA : %s (%s)" % (self.out, mb(size)))


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--shell", required=True, help="unsigned shell IPA from GitHub Actions")
    ap.add_argument("--source", required=True, help="RPG Maker MZ game folder")
    ap.add_argument("--out", required=True, help="output IPA")
    ap.add_argument("--app-name", help="expected target name, e.g. MotherAlicia")
    ap.add_argument("--patch-dir", default="_patch", help="folder of plain PNG updates")
    ap.add_argument("--no-saves", action="store_true", help="do not bundle save/*.rmmzsave")
    ap.add_argument("--keep-ogg", action="store_true",
                    help="ship the original audio format (silent on iOS < 18.4)")
    ap.add_argument("--audio-bitrate", default="128k", help="AAC bitrate, default 128k")
    ap.add_argument("--audio-cache", help="folder for converted audio (default: temp dir)")
    ap.add_argument("--ffmpeg", help="path to ffmpeg.exe (default: from PATH)")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    print("==> packing")
    print("  source         : %s" % args.source)
    Packer(args.shell, args.source, args.out, args.app_name, args.patch_dir,
           not args.no_saves, args.audio_bitrate, args.audio_cache,
           args.ffmpeg, not args.keep_ogg).run(args.dry_run)


if __name__ == "__main__":
    main()
