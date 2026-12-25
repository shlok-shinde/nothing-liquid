#!/usr/bin/env python3
"""Is anything private in what this project publishes?

  check-privacy.py repos       what is on GitHub: every branch of nothing-liquid,
                               dots-hyprland and hyprglass (only the commits that
                               aren't the upstream projects'), and this checkout
  check-privacy.py iso FILE    a USB image: before it is uploaded, and again after

It looks for commit addresses that aren't approved, email addresses, home folders,
network and disk ids in what our commits add, photo data in images, and branches
that aren't meant to be public. In an image, also for commits that aren't on GitHub,
keys, saved networks, passwords and histories.

.github/privacy-allowed.txt lists what is fine to find. PRIVATE_WORDS (a repository
secret in CI) can hold more words to look for, one per line: a match is reported by
its number, never spelled out. Found values are masked: the log is public too.

Needs git and python; images: exiftool (repos), xorriso and unsquashfs (iso).
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

OWNER = "shlok-shinde"
UPSTREAM = {"nothing-liquid": None, "dots-hyprland": "end-4/dots-hyprland", "hyprglass": "hyprnux/hyprglass"}
ROOT = Path(__file__).resolve().parents[2]
PR = os.environ.get("GITHUB_EVENT_NAME") == "pull_request"

ADDRESS = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b")
# getty@tty1.service is systemd's, git@github.com is everybody's
NO_ADDRESS = re.compile(r"(?i)\.(service|socket|timer|target|mount|path|slice|scope|d|conf|png|svg|jpg)$|^git@|^noreply@|"
                        r"@users\.noreply\.github\.com$|@(?:[^@]+\.)?example\.(?:com|org|net|invalid)$|\.invalid$")
TEXT = {
    "a home folder": re.compile(r"/home/(?!(?:user|username|you|me|name)\b)[a-z_][a-z0-9_-]*|/Users/[A-Za-z][\w.-]*|"
                                r"[A-Z]:\\\\?Users\\\\?[A-Za-z][\w.-]*"),
    "a drive's folder": re.compile(r"/run/media/(?!\$)[a-z_][^/\s\"']*/[^\"'\s]+"),
    "a network or Bluetooth address": re.compile(r"(?<![0-9A-Fa-f:])(?!(?:00:){5}00|(?:[Ff]{2}:){5})(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:])"),
    "a disk or device id": re.compile(r"\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b"),
}
PRIVATE_BRANCH = re.compile(r"(?i)(^|[-_/])(local|private|personal|secret)([-_/]|$)")
PHOTO_DATA = re.compile(r"(?i)^(gps.*|artist|author|creator|ownername|cameraownername|.*serialnumber|hostcomputer|by-line|usercomment)$")

allowed_hash, allowed_text = set(), set()
for line in (ROOT / ".github/privacy-allowed.txt").read_text().splitlines():
    line = line.split("#")[0].strip()
    if line.startswith("sha256:"):
        allowed_hash.add(line[7:])
    elif line:
        allowed_text.add(line.lower())
words = [w.strip().lower().encode() for w in os.environ.get("PRIVATE_WORDS", "").splitlines() if len(w.strip()) > 3]
problems = []
EXIFTOOL = shutil.which("exiftool") or shutil.which("exiftool", path="/usr/bin/vendor_perl")  # (Arch's place for it)


def problem(where, what):
    if (where, what) not in problems:
        problems.append((where, what))
        print(f"::error title=Privacy::{where}: {what}" if os.environ.get("GITHUB_ACTIONS") else f"FOUND  {where}: {what}")


def run(*cmd, **kw):
    return subprocess.run([str(c) for c in cmd], check=True, stdout=subprocess.PIPE, **kw).stdout


def git(where, *args, **kw):
    return run("git", "-c", "safe.directory=*", "-C", where, *args, **kw).decode("utf-8", "replace")


def address_ok(a):
    return bool(NO_ADDRESS.search(a)) or hashlib.sha256(a.lower().encode()).hexdigest() in allowed_hash


def masked(a):
    return f"{a[0]}…@{a.split('@')[-1]}"


def check_words(where, data):
    low = data.lower()
    for i, w in enumerate(words, 1):
        if w in low:
            problem(where, f"private word number {i}")


def check_text(where, text):
    for a in set(ADDRESS.findall(text)):
        if not address_ok(a) and a.lower() not in allowed_text:
            problem(where, f"an email address ({masked(a)})")
    for what, rule in TEXT.items():
        for m in set(rule.findall(text)):
            if m.lower() not in allowed_text:
                problem(where, what)


# ── the repositories ─────────────────────────────────────────────────────────

def public(slug, into):
    """Everything GitHub shows of a repository: all its branches and tags."""
    d = into / slug.replace("/", "_")
    if not d.exists():
        run("git", "clone", "-q", "--bare", f"https://github.com/{slug}.git", d)
    return d


def check_repo(name, d, own):
    # who
    n = 0
    for line in git(d, "log", "--format=%h%x1f%ae%x1f%ce%x1f%an%x1f%cn", *own).splitlines():
        n += 1
        commit, *who = line.split("\x1f")
        for a in {x for x in who[:2] if x}:
            if not address_ok(a) and not PR:  # (somebody's pull request has their own address)
                problem(f"{name} {commit}", f"the commit's address ({masked(a)}) isn't an approved one")
        check_words(f"{name} {commit} (its author)", " ".join(who).encode())
    # what they say and what they add (of a merge: what is in neither side)
    log = git(d, "log", "--format=%x1e%h%x1f%B%x1f", "-p", "--cc", "--no-color", "--no-ext-diff", *own)
    for entry in log.split("\x1e")[1:]:
        commit, message, diff = entry.split("\x1f", 2)
        check_text(f"{name} {commit} (its message)", message)
        check_words(f"{name} {commit} (its message)", message.encode())
        path, added, combined = "?", {}, 1
        for line in diff.splitlines():
            if line.startswith("diff "):
                path, combined = line.split(" b/")[-1] if " b/" in line else line.split(" ", 2)[-1], 1
            elif line.startswith("@@@"):
                combined = len(line) - len(line.lstrip("@")) - 1
            elif line.startswith("+++ "):
                continue
            elif "+" in line[:combined]:
                added.setdefault(path, []).append(line[combined:])
        for path, lines in added.items():
            check_text(f"{name} {commit} {path}", "\n".join(lines))
    # the files themselves, images and all: private words
    if words:
        listing = git(d, "rev-list", "--objects", *own).splitlines()
        for line in listing:
            oid, _, path = line.partition(" ")
            if path and git(d, "cat-file", "-t", oid).strip() == "blob":
                check_words(f"{name} {path}", run("git", "-C", d, "cat-file", "blob", oid))
    print(f"{name}: {n} commits of our own checked")


def check_photos(name, d, rev, own_only):
    if not EXIFTOOL:
        if os.environ.get("GITHUB_ACTIONS"):
            sys.exit("needs exiftool")
        print("(exiftool not installed: photo data skipped)")
        return
    ours = git(d, "log", "--format=", "--name-only", "--diff-filter=AM", *own_only).splitlines()
    here = set(git(d, "ls-tree", "-r", "--name-only", rev).splitlines())
    pics = sorted(p for p in set(ours) & here if re.search(r"(?i)\.(png|jpe?g|webp|gif|heic|tiff?|mp4|webm|mov)$", p))
    with tempfile.TemporaryDirectory() as t:
        for p in pics:
            f = Path(t) / ("x" + Path(p).suffix)
            f.write_bytes(run("git", "-C", d, "cat-file", "blob", f"{rev}:{p}"))
            for tag, value in json.loads(run(EXIFTOOL, "-json", f))[0].items():
                if PHOTO_DATA.match(tag) and str(value).strip():
                    problem(f"{name} {p}", f"photo data: {tag}")
    print(f"{name}: {len(pics)} pictures and videos checked for photo data")


def repos(work):
    for name, upstream in UPSTREAM.items():
        d = public(f"{OWNER}/{name}", work)
        own = ["--branches", "--tags"]
        for b in git(d, "for-each-ref", "--format=%(refname:short)", "refs/heads").splitlines():
            if PRIVATE_BRANCH.search(b):
                problem(name, f"the branch {b} is on GitHub")
        if upstream:
            run("git", "-C", d, "fetch", "-q", "--no-tags", f"https://github.com/{upstream}.git", "+refs/heads/*:refs/upstream/heads/*",
                "+refs/tags/*:refs/upstream/tags/*")
            own += ["--not", "--glob=refs/upstream/*"]
        else:
            run("git", "-c", "safe.directory=*", "-C", d, "fetch", "-q", "--no-tags", ROOT, "+HEAD:refs/heads/this-checkout")
        check_repo(name, d, own)
        for b in ("this-checkout",) if not upstream else ("nothing-liquid", "nvidia"):
            if subprocess.run(["git", "-C", d, "rev-parse", "-q", "--verify", f"refs/heads/{b}"], stdout=subprocess.DEVNULL).returncode == 0:
                check_photos(f"{name} ({b})", d, f"refs/heads/{b}", own)
    # what GitHub shows beside the code
    for r in UPSTREAM:
        for what in ("", "/releases?per_page=100"):
            p = subprocess.run(["curl", "-fsSL", "--retry", "3", *(["-H", f"Authorization: Bearer {os.environ['GH_TOKEN']}"] if os.environ.get("GH_TOKEN") else []),
                                f"https://api.github.com/repos/{OWNER}/{r}{what}"], stdout=subprocess.PIPE)
            if p.returncode:
                sys.exit(f"couldn't read {r}{what} from GitHub")
            data = json.loads(p.stdout)
            text = "\n".join(str(x.get(k) or "") for x in (data if isinstance(data, list) else [data]) for k in ("name", "body", "description"))
            check_text(f"{r}'s {'releases' if what else 'description'} page", text)
            check_words(f"{r}'s {'releases' if what else 'description'} page", text.encode())


# ── a USB image ──────────────────────────────────────────────────────────────

STATE = {
    "a private key": re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    "a saved Wi-Fi password": re.compile(rb"(?m)^\s*(psk|Passphrase|PreSharedKey|wpa_passphrase)\s*=\s*\S"),
}
NOT_IN_AN_IMAGE = re.compile(r"(^|/)(\.(bash|zsh|python|lesshst|node_repl)_?history|\.lesshst|authorized_keys|known_hosts|id_(rsa|ed25519|ecdsa)|"
                             r"ssh_host_[a-z0-9]+_key|\.git-credentials|\.netrc|hosts\.yml)$|^var/lib/iwd/.+\.(psk|8021x|open)$|"
                             r"^etc/NetworkManager/system-connections/.+")
# What packages generate from their own files while they are installed
NO_SCAN = re.compile(r"^(etc/pacman\.d/gnupg|etc/ssl|etc/ca-certificates|var/lib/pacman|usr/share/mime)/|^etc/ld\.so\.cache$|"
                     r"^usr/lib/modules/[^/]+/modules\.")


def iso(image, work):
    for tool in ("xorriso", "unsquashfs", "bsdtar"):
        if not shutil.which(tool):
            sys.exit(f"needs {tool}")
    out = subprocess.run(["xorriso", "-indev", str(image), "-find", "/arch/x86_64/airootfs.sfs", "-exec", "report_lba"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode()
    lba = re.search(r"File data lba:\s*\d+\s*,\s*(\d+)", out)
    if not lba:
        sys.exit("no Arch live system in this image")
    offset = str(int(lba.group(1)) * 2048)

    def extract(into, paths):
        (work / "list").write_text("".join(p + "\n" for p in paths))
        p = subprocess.run(["unsquashfs", "-q", "-n", "-no-xattrs", "-no-wildcards", "-o", offset, "-d", str(into), "-ef", str(work / "list"), str(image)],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if p.returncode not in (0, 2):  # (2: a device file, which needs root)
            sys.exit(p.stdout.decode()[-2000:])

    # What no package put there: the rest is Arch's own, and public
    every = [l[len("squashfs-root/"):] for l in run("unsquashfs", "-l", "-o", offset, image).decode("utf-8", "replace").splitlines()
             if l.startswith("squashfs-root/")]
    extract(work / "db", ["var/lib/pacman/local"])
    packaged = set()
    for f in (work / "db/var/lib/pacman/local").glob("*/files"):
        packaged.update(l.rstrip("/") for l in f.read_text(errors="replace").splitlines())
    ours = [p for p in every if p not in packaged]
    if len(packaged) < 10000 or not ours:
        sys.exit("couldn't tell the image's packages apart from the rest")
    for p in every:
        if NOT_IN_AN_IMAGE.search(p) and p not in packaged:
            # (a saved network's file is named after it)
            shown_as = f"{p.rsplit('/', 1)[0]}/…" if re.match(r"var/lib/iwd/|etc/NetworkManager/", p) else p
            problem(f"image /{shown_as}", "a file that belongs to one computer")
    fs = work / "fs"
    extract(fs, [p for p in every if not NO_SCAN.match(p) and (p not in packaged or p.startswith("etc/"))])

    # Nothing Liquid's copy: only commits GitHub already shows, and nothing beside them
    copies = [g for g in fs.rglob("*") if g.is_dir() and (g / "objects").is_dir() and (g / "HEAD").is_file()]
    committed = set()
    if len(copies) < 3:
        problem("image", f"{len(copies)} git copies of Nothing Liquid instead of 3")
    for g in copies:
        name = str(g.relative_to(fs))
        env = {**os.environ, "GIT_DIR": str(g)}
        urls = run("git", "config", "--get-regexp", r"^(remote|submodule)\..*\.url$", env=env).decode().split("\n")
        for u in (l.split(" ", 1)[1] for l in urls if " " in l):
            if not u.startswith("https://github.com/"):
                problem(f"image /{name}", "gets its updates from somewhere other than GitHub")
        slug = re.sub(r"\.git$", "", run("git", "config", "remote.origin.url", env=env).decode().strip()).split("github.com/")[-1]
        have = {l.split()[0] for l in run("git", "cat-file", "--batch-all-objects", "--batch-check", env=env).decode().splitlines() if l.split()[1] == "commit"}
        files = g.parent if g.name == ".git" else (g / run("git", "config", "core.worktree", env=env).decode().strip()).resolve()
        committed.update(str((files / p).relative_to(fs)) for p in git(files, "ls-files", "-z").split("\0") if p)
        # (file modes: unpacked without root, some differ)
        for l in git(files, "-c", "core.fileMode=false", "status", "--porcelain", "--ignored", "--ignore-submodules=all").splitlines():
            problem(f"image /{(files / l[3:]).relative_to(fs)}", "isn't as in the commit")
        if not re.fullmatch(r"[\w.-]+/[\w.-]+", slug):
            continue  # (reported above)
        shown = set(git(public(slug, work), "rev-list", "--all").split())
        unpublished = have - shown
        if unpublished:
            problem(f"image /{name}", f"{len(unpublished)} commits that aren't on GitHub, such as {min(unpublished)[:8]}")
        print(f"image /{name}: {len(have)} commits, {len(have & shown)} of them on GitHub")

    # Everything else that isn't a package's
    count = 0
    for f in fs.rglob("*"):
        if f.is_symlink() or not f.is_file():
            continue
        name = str(f.relative_to(fs))
        data = f.read_bytes()
        check_words(f"image /{name}", data)
        for what, rule in STATE.items():
            if name not in committed and rule.search(data):
                problem(f"image /{name}", what)
        if name in packaged or name in committed or "/.git/objects/" in name or b"\0" in data[:4096]:
            continue
        count += 1
        check_text(f"image /{name}", data.decode("utf-8", "replace"))
    print(f"image: {count} files of our own read, besides the commits and {len(packaged)} files of Arch packages")

    machine = fs / "etc/machine-id"
    if machine.is_file() and re.fullmatch(r"[0-9a-f]{32}", machine.read_text().strip()):
        problem("image /etc/machine-id", "the id of one computer")
    for l in (fs / "etc/shadow").read_text().splitlines() if (fs / "etc/shadow").is_file() else []:
        if l.split(":")[1].startswith("$"):
            problem("image /etc/shadow", f"a password is set for {l.split(':')[0]}")
    sshd = "".join(f.read_text(errors="replace") for f in [*(fs / "etc/ssh").glob("sshd_config.d/*"), fs / "etc/ssh/sshd_config"] if f.is_file())
    if re.search(r"(?im)^\s*PermitEmptyPasswords\s+yes", sshd):
        problem("image /etc/ssh", "lets anybody on the network log in without a password")

    # The boot menus, outside the live system
    boot = work / "boot"
    boot.mkdir()
    subprocess.run(["bsdtar", "-xf", str(image), "-C", str(boot), "--include", "*.cfg", "--include", "*.conf", "--include", "*.txt"], check=True)
    for f in boot.rglob("*"):
        if f.is_file():
            check_text(f"image's boot files, {f.name}", f.read_text(errors="replace"))
            check_words(f"image's boot files, {f.name}", f.read_bytes())


p = argparse.ArgumentParser(description="Is anything private in what this project publishes?")
p.add_argument("what", choices=("repos", "iso"))
p.add_argument("image", nargs="?", type=Path)
p.add_argument("--keep", type=Path, metavar="DIR", help="leave the downloaded repositories in DIR")
a = p.parse_args()
if a.what == "iso" and not (a.image and a.image.is_file()):
    p.error("which image?")
print(f"{len(words)} private words to look for" + ("" if words else " (PRIVATE_WORDS isn't set: the general rules only)"))
with tempfile.TemporaryDirectory(prefix="check-privacy-") as t:
    if a.keep:
        a.keep.mkdir(parents=True, exist_ok=True)
    repos((a.keep or Path(t)).resolve()) if a.what == "repos" else iso(a.image.resolve(), Path(t))
print(f"{len(problems)} problems" if problems else "nothing private found")
sys.exit(bool(problems))
