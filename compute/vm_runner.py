#!/usr/bin/env python3
"""【案・未導入】計算用 VM の中で 1 回だけ走る（root・標準ライブラリだけ・AI なし）。

入力の SHA-256 を照合 → 依存を入れる → 鍵も外向き通信も無い別ユーザーで決め打ちのコマンドだけ流す → 結果と ID トークンを置く。
照合が合わない・途中で失敗したときは out/…/failed だけを置く（中身は failed か auth の 1 語。理由は書かない）。

自社リポの写し（cmd.json に "repo": true。j-4990）: Node 24 を入れ、流すユーザーが npm ci・pip で依存を取れるよう外向き通信を許す。
metadata（169.254.0.0/16・fd20:ce::254・fe80::/10。VM の権限＝GCS の書き込みと ID トークン）にはどのモードでも届かせない。
流すのは決め打ちの /opt/hq/repo.py だけ（npm ci → npm run <script> / pytest / build → serve → 撮影）。任意のシェルは受け取らない。
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import re
import stat
import subprocess
import sys
import tarfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

META = "http://metadata.google.internal/computeMetadata/v1/instance/"
WORK, OUT = Path("/srv/hq/src"), Path("/srv/hq/out")
USER = "hqrunner"
MAX_INPUT, MAX_TOTAL, MAX_MEMBERS = 100 << 20, 160 << 20, 5000  # 送り手（app/gcp_compute/archive.py）と同じ値
MAX_LOG, MAX_SHOT = 4 << 20, 4 << 20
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


def params(read) -> dict[str, str]:
    out = {k: read(f"attributes/hq-{k}").strip() for k in SHAPES}
    for key, value in out.items():
        if not re.fullmatch(SHAPES[key], value):
            raise SystemExit("bad parameter")
    return out


def unpack(data: bytes, sha: str, dest: Path) -> dict:
    """照合してから展開する。通常ファイルだけ・フォルダの外には書かない。cmd.json も同じ SHA-256 の中にある。"""
    if len(data) > MAX_INPUT or hashlib.sha256(data).hexdigest() != sha:
        raise ValueError("sha256 mismatch")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        total = count = 0
        for info in tar:
            total, count = total + max(info.size, 0), count + 1
            if total > MAX_TOTAL or count > MAX_MEMBERS:
                raise ValueError("too large")
            parts = info.name.split("/")
            if not info.isreg() or info.name.startswith("/") or ".." in parts or "" in parts or info.size > 8 << 20:
                raise ValueError("bad member")
            path = dest.joinpath(*parts)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(tar.extractfile(info).read())
    return json.loads((dest / ".hq-compute/cmd.json").read_text())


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


def argv(cmd: dict, kind: str, out: Path, python: str = "/opt/hq/venv/bin/python") -> list[str]:
    """決め打ち。cmd.json の文字は形を見てから引数 1 個として渡す（シェルを通さない）。"""
    if cmd.get("kind") != kind:
        raise ValueError("kind mismatch")
    if cmd.get("repo") is True:  # 自社リポ（j-4990）: 形を見た写しを JSON 1 個の引数として、決め打ちの repo.py に渡す
        return [python, "-I", "/opt/hq/repo.py", str(out), kind, json.dumps(repo_cmd(cmd, kind), sort_keys=True)]
    if kind == "run" or "repo" in cmd:
        raise ValueError("bad args")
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


def collect(out: Path, log: bytes, code: int) -> bytes:
    """結果を集める。リンク・FIFO は読まない・許した名前だけ・ログは末尾だけ。ログと終了コードは root が持っている物を使う。"""
    files: dict[str, bytes] = {"log.txt": log[-MAX_LOG:], "exit.json": json.dumps({"code": code}).encode()}
    for rel in ["junit.xml", *[f"shots/{n}" for n in sorted(os.listdir(out / "shots") if (out / "shots").is_dir() and not (out / "shots").is_symlink() else [])]]:
        if not re.fullmatch(r"junit\.xml|shots/[A-Za-z0-9_-]{1,60}\.png", rel):
            continue
        try:
            fd = os.open(out / rel, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            continue
        with os.fdopen(fd, "rb") as fh:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                continue
            data = fh.read((10 << 20) + 1)
        if len(data) <= 10 << 20 and (not rel.startswith("shots/") or len(data) <= MAX_SHOT):
            files[rel] = data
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
        return res.read(MAX_INPUT + 1)


def prepare(kind: str, repo: bool = False) -> None:
    sh = lambda *a: subprocess.run(a, check=True, timeout=600)  # noqa: E731
    sh("apt-get", "update", "-qq")
    sh("apt-get", "install", "-y", "-qq", "--no-install-recommends", "python3-venv", "git", "tmux", "imagemagick", "ffmpeg", "iptables",
       *(["g++", "make", "xz-utils"] if repo else []))
    sh("python3", "-m", "venv", "/opt/hq/venv")
    pkgs = [*([] if repo else PIP), *(["playwright==1.57.0"] if kind == "shots" else [])]
    if pkgs:
        sh("/opt/hq/venv/bin/pip", "install", "-q", *pkgs)
    if kind == "shots":
        os.environ["PLAYWRIGHT_BROWSERS_PATH"] = "/opt/hq/browsers"
        sh("/opt/hq/venv/bin/python", "-m", "playwright", "install", "--with-deps", "chromium")
        Path("/opt/hq/shots.py").write_text(SHOTS)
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
    p = params(lambda path: meta(path))
    side = f"{p['job']}/{p['run']}"
    try:
        cmd = unpack(gcs(p, "GET", f"in/{side}/input.tar.gz"), p["sha256"], WORK)
        args = argv(cmd, p["kind"], OUT)
        repo = cmd.get("repo") is True
        prepare(p["kind"], repo)
        OUT.mkdir(parents=True)
        for path in (WORK, OUT):
            subprocess.run(["chown", "-R", f"{USER}:{USER}", str(path)], check=True)
        env = {"PATH": ("/opt/hq/node/bin:" if repo else "") + "/usr/bin:/bin", "HOME": f"/home/{USER}", "LANG": "C.UTF-8", "PLAYWRIGHT_BROWSERS_PATH": "/opt/hq/browsers",
               "GIT_CONFIG_COUNT": "3", "GIT_CONFIG_KEY_0": "user.name", "GIT_CONFIG_VALUE_0": "hq", "GIT_CONFIG_KEY_1": "user.email",
               "GIT_CONFIG_VALUE_1": "hq@example.invalid", "GIT_CONFIG_KEY_2": "init.defaultBranch", "GIT_CONFIG_VALUE_2": "master"}
        for prep in (["git", "init", "-q"], ["git", "add", "-f", "."], ["git", "commit", "-q", "-m", "copy"]):
            subprocess.run(prep, cwd=WORK, env=env, user=USER, group=USER, check=True, timeout=120)
        with open("/opt/hq/log.txt", "wb") as log:
            code = subprocess.run(args, cwd=WORK, env=env, user=USER, group=USER, stdout=log, stderr=subprocess.STDOUT, timeout=1800).returncode
        subprocess.run(["pkill", "-KILL", "-u", USER])
        with open("/opt/hq/log.txt", "rb") as fh:
            fh.seek(max(0, os.fstat(fh.fileno()).st_size - MAX_LOG))
            tail = fh.read(MAX_LOG)
        result = collect(OUT, tail, code)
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
