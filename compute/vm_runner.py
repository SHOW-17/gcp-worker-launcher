#!/usr/bin/env python3
"""【案・未導入】計算用 VM の中で 1 回だけ走る（root・標準ライブラリだけ・AI なし）。

入力の SHA-256 を照合 → 依存を入れる → 鍵も外向き通信も無い別ユーザーで決め打ちのコマンドだけ流す → 結果と ID トークンを置く。
照合が合わない・途中で失敗したときは out/…/failed だけを置く（中身は failed か auth の 1 語。理由は書かない）。

自社リポの写し（cmd.json に "repo": true。j-4990）: Node 24 を入れ、流すユーザーが npm ci・pip で依存を取れるよう外向き通信を許す。
metadata（169.254.0.0/16・fd20:ce::254・fe80::/10。VM の権限＝GCS の書き込みと ID トークン）にはどのモードでも届かせない。
流すのは決め打ちの /opt/hq/repo.py だけ（npm ci → npm run <script> / pytest / build → serve → 撮影）。任意のシェルは受け取らない。

文字起こし（kind=transcribe。j-5015）: root が faster-whisper とモデル（版を固定）を入れてから、流すユーザーは外向き通信なし（HQ の写しと同じ規則）で
決め打ちの /opt/hq/transcribe.py だけを流す。録音は結果を置いた後にこの VM の上で消す（ディスクも VM と一緒に消える）。
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

META = "http://metadata.google.internal/computeMetadata/v1/instance/"
WORK, OUT = Path("/srv/hq/src"), Path("/srv/hq/out")
USER = "hqrunner"
MAX_INPUT, MAX_TOTAL, MAX_MEMBERS = 100 << 20, 160 << 20, 5000  # 送り手（app/gcp_compute/archive.py）と同じ値
MAX_LOG, MAX_SHOT = 4 << 20, 4 << 20
# 流すコマンドの上限（秒）。準備が長引いた分は縮め、vm_startup.sh の 45 分より 2 分前までに終える（結果を置く時間を残す・j-5920）
RUN_SEC, RUN_UNTIL_SEC = 40 * 60, 43 * 60
PIP = ["fastapi==0.141.1", "starlette==1.6.0", "uvicorn==0.52.4", "Jinja2==3.1.6", "PyYAML==6.0.3", "python-multipart==0.0.32",
       "httpx==0.28.1", "pywebpush==2.5.0", "requests==2.34.2", "pytest==9.1.1", "cryptography==50.0.1"]
SHAPES = {"job": r"j-[0-9]{4,6}", "run": r"[1-9][0-9]{0,3}", "sha256": r"[0-9a-f]{64}", "kind": r"pytest|shots|run", "bucket": r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]"}
TEST, EXPR = r"app/tests/test_[a-z0-9_]{1,80}\.py", r"[A-Za-z0-9_]+(?: (?:and|or|not|[A-Za-z0-9_]+))*"
PAGE = r"/[a-z0-9/_-]{0,60}"
# 自社リポ（j-4990。app/gcp_compute/spec.py の repo_command と同じ形）
REPO_TEST, SCRIPT = r"(?:[A-Za-z0-9_][A-Za-z0-9_-]{0,60}/){0,6}test_[A-Za-z0-9_]{1,80}\.py", r"[a-z0-9][a-z0-9:_.-]{0,40}"
NODE_MAJOR = 24
NODE_DIST = f"https://nodejs.org/dist/latest-v{NODE_MAJOR}.x/"
METADATA_V4, METADATA_V6 = "169.254.0.0/16", ("fd20:ce::254", "fe80::/10")
# 文字起こし（j-5015。app/gcp_compute/spec.py の transcribe_command・archive.pack(audio=True) と同じ形）
# 録音は変換前（m4a など）のまま来るので、文字起こしの写しだけ大きい枠（j-5060。archive.MAX_AUDIO・MAX_AUDIO_INPUT と同じ値）
MAX_AUDIO = 300 << 20
MAX_AUDIO_INPUT = MAX_AUDIO + (1 << 20)
WINDOW_SEC = {"small": 35 * 60, "medium": 12 * 60}  # 1 回の窓の上限（spec.MAX_AUDIO_SEC と同じ）
AUDIO = r"audio/input\.(?:opus|ogg|m4a|mp3|wav|flac)"
WHISPER_PIP = "faster-whisper==1.2.1"
# モデルは Hugging Face の版（コミット）を固定して取る。small 約 0.5GB・medium 約 1.5GB
MODELS = {"small": ("Systran/faster-whisper-small", "536b0662742c02347bc0e980a01041f333bce120"),
          "medium": ("Systran/faster-whisper-medium", "08e178d48790749d25932bbc082711ddcfdfbc4f")}
MAX_TEXT = 10 << 20


def params(read) -> dict[str, str]:
    out = {k: read(f"attributes/hq-{k}").strip() for k in SHAPES}
    for key, value in out.items():
        if not re.fullmatch(SHAPES[key], value):
            raise SystemExit("bad parameter")
    return out


def unpack(data: bytes, sha: str, dest: Path) -> dict:
    """照合してから展開する。通常ファイルだけ・フォルダの外には書かない。cmd.json も同じ SHA-256 の中にある。"""
    if len(data) > MAX_AUDIO_INPUT or hashlib.sha256(data).hexdigest() != sha:
        raise ValueError("sha256 mismatch")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        total = count = 0
        for info in tar:
            parts = info.name.split("/")
            big = re.fullmatch(AUDIO, info.name) and info.size <= MAX_AUDIO  # 録音 1 本だけは 8MB を超えてよい・合計には数えない（j-5060）
            total, count = total + (0 if big else max(info.size, 0)), count + 1
            if total > MAX_TOTAL or count > MAX_MEMBERS:
                raise ValueError("too large")
            if not info.isreg() or info.name.startswith("/") or ".." in parts or "" in parts or info.size > 8 << 20 and not big:
                raise ValueError("bad member")
            path = dest.joinpath(*parts)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(tar.extractfile(info).read())
    cmd = json.loads((dest / ".hq-compute/cmd.json").read_text())
    if len(data) > MAX_INPUT and (not isinstance(cmd, dict) or cmd.get("kind") != "transcribe"):  # 大きい枠は文字起こしの写しだけ
        raise ValueError("too large")
    return cmd


def repo_cmd(cmd: dict, kind: str) -> dict:
    """自社リポの cmd.json の形を見て、決め打ちの欄だけの写しを返す（形が違えば ValueError）。"""
    scripts = cmd.get("scripts", [])
    if not isinstance(scripts, list) or len(scripts) > 5 or not all(isinstance(x, str) and re.fullmatch(SCRIPT, x) for x in scripts):
        raise ValueError("bad args")
    if kind == "run":
        if not scripts or set(cmd) - {"kind", "repo", "scripts"}:
            raise ValueError("bad args")
        return {"kind": kind, "scripts": scripts}
    if kind == "pytest":
        tests, expr = cmd.get("tests", []), cmd.get("expr", "")
        if scripts or not isinstance(tests, list) or len(tests) > 40 or not all(isinstance(t, str) and re.fullmatch(REPO_TEST, t) for t in tests) \
                or not isinstance(expr, str) or expr and not re.fullmatch(EXPR, expr) or set(cmd) - {"kind", "repo", "tests", "expr"}:
            raise ValueError("bad args")
        return {"kind": kind, "tests": tests, "expr": expr}
    pages, serve, port = cmd.get("pages", []), cmd.get("serve"), cmd.get("port")
    if not isinstance(pages, list) or not pages or len(pages) > 40 or not all(isinstance(x, str) and re.fullmatch(PAGE, x) and "//" not in x for x in pages) \
            or not isinstance(serve, str) or not re.fullmatch(SCRIPT, serve) or type(port) is not int or not 1024 <= port <= 65535 \
            or set(cmd) - {"kind", "repo", "pages", "scripts", "serve", "port"}:
        raise ValueError("bad args")
    return {"kind": kind, "pages": pages, "scripts": scripts, "serve": serve, "port": port}


def transcribe_cmd(cmd: dict) -> dict:
    """文字起こしの cmd.json の形を見て、決め打ちの欄だけの写しを返す（形が違えば ValueError）。"""
    model, audio, offset = cmd.get("model"), cmd.get("audio"), cmd.get("offset")
    base = {"kind", "model", "lang", "audio", "offset"}
    if set(cmd) not in (base, base | {"start", "length"}) or model not in MODELS or cmd.get("lang") != "ja" \
            or not isinstance(audio, str) or not re.fullmatch(AUDIO, audio) or type(offset) is not int or not 0 <= offset <= 86400:
        raise ValueError("bad args")
    if "start" not in cmd:  # 前もって 16kHz にして分けた録音（j-5015 の形）。そのまま文字にする
        return {"model": model, "audio": audio, "offset": offset}
    start, length = cmd["start"], cmd["length"]  # 変換前の録音の窓（j-5060）。VM が窓だけを 16kHz モノラルに変える
    if type(start) is not int or not 0 <= start <= 6 * 3600 or type(length) is not int or not 1 <= length <= WINDOW_SEC[model]:
        raise ValueError("bad args")
    return {"model": model, "audio": audio, "offset": offset, "start": start, "length": length}


# workflow の kind（VM の区分）→ その区分の VM で cmd.json が選べる種類（j-5015）。workflow を変えずに種類を足すため、
# 区分は今の選択肢（pytest・shots・run）のまま、本当の種類は SHA-256 で縛った写しの cmd.json で決める。ここに無い組は流さない
ROUTES = {"pytest": ("pytest",), "shots": ("shots",), "run": ("run", "transcribe")}


def route(vm_kind: str, cmd: dict) -> str:
    kind = cmd.get("kind")
    if not isinstance(kind, str) or kind not in ROUTES.get(vm_kind, ()):
        raise ValueError("kind mismatch")
    return kind


def argv(cmd: dict, kind: str, out: Path, python: str = "/opt/hq/venv/bin/python") -> list[str]:
    """決め打ち。cmd.json の文字は形を見てから引数 1 個として渡す（シェルを通さない）。"""
    if cmd.get("kind") != kind:
        raise ValueError("kind mismatch")
    if cmd.get("repo") is True:  # 自社リポ（j-4990）: 形を見た写しを JSON 1 個の引数として、決め打ちの repo.py に渡す
        return [python, "-I", "/opt/hq/repo.py", str(out), kind, json.dumps(repo_cmd(cmd, kind), sort_keys=True)]
    if kind == "run" or "repo" in cmd:
        raise ValueError("bad args")
    if kind == "transcribe":  # 決め打ちの transcribe.py に、形を見た写しを JSON 1 個の引数で渡す
        return [python, "-I", "/opt/hq/transcribe.py", str(out), json.dumps(transcribe_cmd(cmd), sort_keys=True)]
    if kind == "pytest":
        tests, expr = cmd.get("tests", []), cmd.get("expr", "")
        if not isinstance(tests, list) or not all(isinstance(t, str) and re.fullmatch(TEST, t) for t in tests) or expr and not re.fullmatch(EXPR, expr):
            raise ValueError("bad args")
        return [python, "-m", "pytest", "-q", "-p", "no:cacheprovider", f"--junitxml={out}/junit.xml", *(["-k", expr] if expr else []), *(tests or ["app/tests"])]
    pages = cmd.get("pages", [])
    if not isinstance(pages, list) or not pages or not all(isinstance(p, str) and re.fullmatch(PAGE, p) and "//" not in p for p in pages):
        raise ValueError("bad args")
    return [python, "-I", "/opt/hq/shots.py", str(out), *pages]


SHOTS = '''import os, subprocess, sys, time, urllib.request
from playwright.sync_api import sync_playwright
out, pages = sys.argv[1], sys.argv[2:]
os.makedirs(out + "/shots", exist_ok=True)
srv = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "18090"], env={**os.environ, "HQ_ROOT": os.getcwd()})
try:
    for _ in range(60):
        try:
            urllib.request.urlopen("http://127.0.0.1:18090/", timeout=2); break
        except Exception:
            time.sleep(1)
    with sync_playwright() as p:
        b = p.chromium.launch()
        for width, tag in ((1280, "pc"), (390, "sp")):
            page = b.new_page(viewport={"width": width, "height": 844})
            for i, path in enumerate(pages):
                page.goto("http://127.0.0.1:18090" + path)
                page.screenshot(path=f"{out}/shots/{tag}-{i}.png")
        b.close()
finally:
    srv.terminate()
'''


# 自社リポの決め打ちの手順（j-4990）。流すユーザー（hqrunner）が写しの中で動かす。外向き通信はあるが metadata には届かない
REPO = '''import json, os, signal, subprocess, sys, time, urllib.error, urllib.request
out, kind, cmd = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
env = dict(os.environ, CI="1", NEXT_TELEMETRY_DISABLED="1", npm_config_fund="false", npm_config_audit="false", npm_config_update_notifier="false")


def sh(*a, extra=None):
    print("$ " + " ".join(a), flush=True)
    return subprocess.run(a, env=dict(env, **(extra or {}))).returncode


def steps():
    rc = 0
    if os.path.exists("package.json"):
        rc = sh("npm", "ci") if os.path.exists("package-lock.json") else sh("npm", "install")
    for name in cmd["scripts"] if not rc else []:
        rc = sh("npm", "run", name)
        if rc:
            break
    return rc


if kind == "run":
    sys.exit(steps())
if kind == "pytest":
    venv = os.path.expanduser("~/venv")
    sh("python3", "-m", "venv", venv)
    pip = [venv + "/bin/python", "-m", "pip", "install", "-q"]
    sh(*pip, "pytest")
    reqs = [f for f in ("requirements.txt", "requirements-dev.txt") if os.path.exists(f)]
    for f in reqs:
        sh(*pip, "-r", f)  # 入らなくても pytest は流す（落ちたテストとして結果に出る）
    if not reqs and os.path.exists("pyproject.toml"):
        sh(*pip, "-e", ".")
    k = ["-k", cmd["expr"]] if cmd["expr"] else []
    sys.exit(sh(venv + "/bin/python", "-m", "pytest", "-q", "-p", "no:cacheprovider", "--junitxml=" + out + "/junit.xml", *k, *cmd["tests"]))
rc = steps()
if rc:
    sys.exit(rc)
from playwright.sync_api import sync_playwright
port = str(cmd["port"])
os.makedirs(out + "/shots", exist_ok=True)
srv = subprocess.Popen(["npm", "run", cmd["serve"]], env=dict(env, PORT=port, HOSTNAME="127.0.0.1", HOST="127.0.0.1"), start_new_session=True)
try:
    for _ in range(180):
        try:
            urllib.request.urlopen("http://127.0.0.1:" + port + "/", timeout=2); break
        except urllib.error.HTTPError:
            break  # 応答はある（/ が 404 などでも立っている）
        except Exception:
            if srv.poll() is not None:
                sys.exit(3)
            time.sleep(1)
    with sync_playwright() as p:
        b = p.chromium.launch()
        for width, tag in ((1280, "pc"), (390, "sp")):
            page = b.new_page(viewport={"width": width, "height": 844})
            for i, path in enumerate(cmd["pages"]):
                page.goto("http://127.0.0.1:" + port + path, timeout=60000)
                page.screenshot(path=f"{out}/shots/{tag}-{i}.png")
        b.close()
finally:
    try:
        os.killpg(srv.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
'''


# 文字起こし（j-5015）。流すユーザー（hqrunner）が外向き通信なしで動かす。モデルは root が先に /opt/hq/models/<名> に置いた物だけ読む
# 変換前の録音（cmd に start・length がある・j-5060）は、その窓だけを ffmpeg（root が apt で入れた物）で 16kHz モノラルの wav にしてから読む。
# wav は写しのフォルダ（このユーザーの物・結果を置く前に root が消す）に置く。結果の時刻には offset と start を足す
TRANSCRIBE = '''import json, os, subprocess, sys, time
os.environ["HF_HUB_OFFLINE"] = "1"
from faster_whisper import WhisperModel
out, cmd = sys.argv[1], json.loads(sys.argv[2])
off = cmd["offset"] + cmd.get("start", 0)
t0 = time.time()
src = cmd["audio"]
if "length" in cmd:
    src = "audio/window.wav"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-ss", str(cmd["start"]), "-t", str(cmd["length"]), "-i", cmd["audio"],
                    "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-y", src], check=True, timeout=900)
    print("converted_sec=%.0f" % (time.time() - t0), flush=True)
model = WhisperModel("/opt/hq/models/" + cmd["model"], device="cpu", compute_type="int8", cpu_threads=os.cpu_count() or 2)
segments, info = model.transcribe(src, language="ja", beam_size=5, vad_filter=True, condition_on_previous_text=False)


def hms(sec):
    sec = int(sec)
    return "%02d:%02d:%02d" % (sec // 3600, sec % 3600 // 60, sec % 60)


rows, lines = [], []
for seg in segments:
    text = seg.text.strip()
    rows.append({"start": round(seg.start + off, 2), "end": round(seg.end + off, 2), "text": text})
    lines.append("[" + hms(seg.start + off) + "] " + text)
    print(hms(seg.start + off), flush=True)  # ログには時刻だけ（本文は結果のファイルにだけ置く）
with open(out + "/segments.json", "w", encoding="utf-8") as fh:
    json.dump(rows, fh, ensure_ascii=False)
with open(out + "/transcript.txt", "w", encoding="utf-8") as fh:
    fh.write("\\n".join(lines) + "\\n")
print("segments=%d audio_sec=%.0f took_sec=%.0f" % (len(rows), info.duration, time.time() - t0), flush=True)
'''


def node_tarball(sums: str) -> tuple[str, str]:
    """SHASUMS256.txt から linux-x64 の tar.xz の (名前, SHA-256)。無い・形が違えば ValueError。"""
    m = re.search(rf"^([0-9a-f]{{64}})  (node-v{NODE_MAJOR}\.[0-9]+\.[0-9]+-linux-x64\.tar\.xz)$", sums, re.M)
    if not m:
        raise ValueError("node tarball not listed")
    return m.group(2), m.group(1)


def fetch(url: str, limit: int = 100 << 20) -> bytes:
    with urllib.request.urlopen(url, timeout=120) as res:
        data = res.read(limit + 1)
    if len(data) > limit:
        raise ValueError("too large")
    return data


def install_node(get=fetch) -> None:
    """Node を nodejs.org の公式の tar.xz から /opt/hq/node に置く。SHA-256 を SHASUMS256.txt と照合してから展開する。"""
    name, sha = node_tarball(get(NODE_DIST + "SHASUMS256.txt", 1 << 20).decode())
    data = get(NODE_DIST + name)
    if hashlib.sha256(data).hexdigest() != sha:
        raise ValueError("node sha256 mismatch")
    Path("/opt/hq/node").mkdir(parents=True, exist_ok=True)
    subprocess.run(["tar", "-xJf", "-", "-C", "/opt/hq/node", "--strip-components=1", "--no-same-owner"], input=data, check=True, timeout=300)


def firewall(repo: bool) -> list[list[str]]:
    """流すユーザーの外向きの規則（iptables の引数の並び）。HQ の写しは 127.0.0.1 だけ。自社リポは metadata だけ塞ぐ（npm ci・pip のため）。"""
    rules: list[list[str]] = []
    for ipt in ("iptables", "ip6tables"):
        own = [ipt, "-A", "OUTPUT", "-m", "owner", "--uid-owner", USER]
        if repo:
            for dest in ((METADATA_V4,) if ipt == "iptables" else METADATA_V6):
                rules.append([*own, "-d", dest, "-j", "REJECT"])
            continue
        for proto in ("udp", "tcp"):  # 127.0.0.53 の名前解決も外向きの口になるので塞ぐ
            rules.append([*own, "-p", proto, "--dport", "53", "-j", "REJECT"])
        rules.append([*own, "-o", "lo", "-j", "ACCEPT"])
        rules.append([*own, "-j", "REJECT"])
    return rules


def run_limit(spent: float) -> int:
    """runner が動き出してから spent 秒たった時点で、流すコマンドに使ってよい秒数。"""
    return max(60, min(RUN_SEC, int(RUN_UNTIL_SEC - spent)))


def run_limited(args: list[str], limit: int, **kw) -> tuple[int, int]:
    """(終了コード, 打ち切った上限の秒数か 0)。上限に当たっても例外にせず、そこまでのログを返せるようにする（j-5920）。"""
    try:
        return subprocess.run(args, timeout=limit, **kw).returncode, 0
    except subprocess.TimeoutExpired:
        return 124, limit


def collect(out: Path, log: bytes, code: int, timeout: int = 0) -> bytes:
    """結果を集める。リンク・FIFO は読まない・許した名前だけ・ログは末尾だけ。ログと終了コードは root が持っている物を使う。"""
    files: dict[str, bytes] = {"log.txt": log[-MAX_LOG:]}
    junit: dict[str, object] = {"why": "missing"}  # junit.xml を入れなかった理由と大きさ。exit.json に書く（受け取る側は archive.exit_note・j-5788）
    for rel in ["junit.xml", "transcript.txt", "segments.json", *[f"shots/{n}" for n in sorted(os.listdir(out / "shots") if (out / "shots").is_dir() and not (out / "shots").is_symlink() else [])]]:
        if not re.fullmatch(r"junit\.xml|transcript\.txt|segments\.json|shots/[A-Za-z0-9_-]{1,60}\.png", rel):
            continue
        try:
            fd = os.open(out / rel, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError as exc:
            if rel == "junit.xml" and not isinstance(exc, FileNotFoundError):
                junit = {"why": "not_regular"}  # リンクなど
            continue
        with os.fdopen(fd, "rb") as fh:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                junit = {"why": "not_regular"} if rel == "junit.xml" else junit
                continue
            data = fh.read((10 << 20) + 1)
        if rel == "junit.xml" and len(data) > 10 << 20:
            junit = {"why": "too_big", "bytes": max(info.st_size, len(data))}
        if len(data) <= 10 << 20 and (not rel.startswith("shots/") or len(data) <= MAX_SHOT):
            files[rel] = data
    files["exit.json"] = json.dumps({"code": code, **({"timeout": timeout} if timeout else {}), **({} if "junit.xml" in files else {"junit": junit})}).encode()
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w:gz", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return raw.getvalue()


def attest(result: bytes, p: dict[str, str], identity) -> bytes:
    sha = hashlib.sha256(result).hexdigest()
    return json.dumps({"sha256": sha, "id_token": identity(f"hq-compute:{p['job']}:{p['run']}:{sha}")}).encode()


# ---- ここから下は VM の上でだけ動く（テストでは呼ばない） ----

def meta(path: str) -> str:
    req = urllib.request.Request(META + path, headers={"Metadata-Flavor": "Google"})
    with urllib.request.urlopen(req, timeout=20) as res:
        return res.read(1 << 16).decode()


def gcs(p: dict[str, str], method: str, name: str, data: bytes | None = None) -> bytes:
    token = json.loads(meta("service-accounts/default/token"))["access_token"]
    if method == "GET":
        url = f"https://storage.googleapis.com/storage/v1/b/{p['bucket']}/o/{urllib.parse.quote(name, safe='')}?alt=media"
    else:
        url = f"https://storage.googleapis.com/upload/storage/v1/b/{p['bucket']}/o?" + urllib.parse.urlencode(
            {"uploadType": "media", "name": name, "ifGenerationMatch": "0"})
    req = urllib.request.Request(url, data=data, method=method, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=120) as res:
        return res.read(MAX_AUDIO_INPUT + 1)  # 文字起こしの写しが一番大きい（j-5060）。種類ごとの上限は unpack が見る


def install_model(name: str, sh) -> None:
    """faster-whisper のモデルを、版（コミット）を固定して /opt/hq/models/<名> に置く（root・外向き通信あり）。"""
    repo_id, rev = MODELS[name]
    code = ("import sys; from huggingface_hub import snapshot_download; "
            "snapshot_download(sys.argv[1], revision=sys.argv[2], local_dir=sys.argv[3], allow_patterns=['config.json', 'model.bin', 'tokenizer.json', 'vocabulary*'])")
    sh("/opt/hq/venv/bin/python", "-I", "-c", code, repo_id, rev, f"/opt/hq/models/{name}")
    sh("chmod", "-R", "a+rX", "/opt/hq/models")


def prepare(kind: str, repo: bool = False, model: str = "") -> None:
    sh = lambda *a: subprocess.run(a, check=True, timeout=600)  # noqa: E731
    sh("apt-get", "update", "-qq")
    sh("apt-get", "install", "-y", "-qq", "--no-install-recommends", "python3-venv", "git", "tmux", "imagemagick", "ffmpeg", "iptables",
       *(["g++", "make", "xz-utils"] if repo else []))
    sh("python3", "-m", "venv", "/opt/hq/venv")
    pkgs = [WHISPER_PIP] if kind == "transcribe" else [*([] if repo else PIP), *(["playwright==1.57.0"] if kind == "shots" else [])]
    if pkgs:
        sh("/opt/hq/venv/bin/pip", "install", "-q", *pkgs)
    if kind == "shots":
        os.environ["PLAYWRIGHT_BROWSERS_PATH"] = "/opt/hq/browsers"
        sh("/opt/hq/venv/bin/python", "-m", "playwright", "install", "--with-deps", "chromium")
        Path("/opt/hq/shots.py").write_text(SHOTS)
    if kind == "transcribe":
        install_model(model, sh)
        Path("/opt/hq/transcribe.py").write_text(TRANSCRIBE)
    if repo:
        install_node()
        Path("/opt/hq/repo.py").write_text(REPO)
    sh("useradd", "--system", "--create-home", "--shell", "/usr/sbin/nologin", USER)
    sh("chmod", "755", "/opt/hq")
    # 流すコードには metadata（＝VM の権限）を渡さない。HQ の写しは外向き通信も渡さず 127.0.0.1 だけ許す（firewall）
    for rule in firewall(repo):
        sh(*rule)


def mark(exc: BaseException) -> bytes:
    """GCS か metadata に断られた（401・403）ときだけ auth。受け取った側は 1 回で止まる。"""
    return b"auth" if isinstance(exc, urllib.error.HTTPError) and exc.code in (401, 403) else b"failed"


def main() -> int:
    began = time.monotonic()
    p = params(lambda path: meta(path))
    side = f"{p['job']}/{p['run']}"
    try:
        cmd = unpack(gcs(p, "GET", f"in/{side}/input.tar.gz"), p["sha256"], WORK)
        kind = route(p["kind"], cmd)
        args = argv(cmd, kind, OUT)
        repo = cmd.get("repo") is True
        prepare(kind, repo, cmd.get("model", "") if kind == "transcribe" else "")
        OUT.mkdir(parents=True)
        for path in (WORK, OUT):
            subprocess.run(["chown", "-R", f"{USER}:{USER}", str(path)], check=True)
        env = {"PATH": ("/opt/hq/node/bin:" if repo else "") + "/usr/bin:/bin", "HOME": f"/home/{USER}", "LANG": "C.UTF-8", "PLAYWRIGHT_BROWSERS_PATH": "/opt/hq/browsers",
               "GIT_CONFIG_COUNT": "3", "GIT_CONFIG_KEY_0": "user.name", "GIT_CONFIG_VALUE_0": "hq", "GIT_CONFIG_KEY_1": "user.email",
               "GIT_CONFIG_VALUE_1": "hq@example.invalid", "GIT_CONFIG_KEY_2": "init.defaultBranch", "GIT_CONFIG_VALUE_2": "master"}
        for prep in (["git", "init", "-q"], ["git", "add", "-f", "."], ["git", "commit", "-q", "-m", "copy"]):
            subprocess.run(prep, cwd=WORK, env=env, user=USER, group=USER, check=True, timeout=120)
        with open("/opt/hq/log.txt", "wb") as log:
            limit = run_limit(time.monotonic() - began)
            code, cut = run_limited(args, limit, cwd=WORK, env={**env, "HQ_TEST_LIMIT_SEC": str(limit)}, user=USER, group=USER, stdout=log, stderr=subprocess.STDOUT)
        subprocess.run(["pkill", "-KILL", "-u", USER])
        with open("/opt/hq/log.txt", "rb") as fh:
            fh.seek(max(0, os.fstat(fh.fileno()).st_size - MAX_LOG))
            tail = fh.read(MAX_LOG)
        result = collect(OUT, tail, code, cut)
        if kind == "transcribe":  # 録音と結果の写しを、置く前にこの VM の上から消す（ディスクも VM と一緒に消える）
            shutil.rmtree(WORK, ignore_errors=True)
            shutil.rmtree(OUT, ignore_errors=True)
        gcs(p, "POST", f"out/{side}/result.tar.gz", result)
        note = attest(result, p, lambda aud: meta("service-accounts/default/identity?" + urllib.parse.urlencode({"audience": aud, "format": "full"})))
        gcs(p, "POST", f"out/{side}/attest.json", note)
        return 0
    except BaseException as exc:  # noqa: BLE001
        print(type(exc).__name__, file=sys.stderr)
        gcs(p, "POST", f"out/{side}/failed", mark(exc))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
