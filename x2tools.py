#!/usr/bin/env python3
"""Persistent DNS, APT mirror and MTU settings for Ubuntu and Debian."""

import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit


BACKUPS = Path("/var/backups/x2tools")
APT = Path("/etc/apt")
NETWORK = Path("/etc/systemd/network")
DEFAULT_RESOLVERS = (
    ("Cloudflare", "1.1.1.1 1.0.0.1"),
    ("Google", "8.8.8.8 8.8.4.4"),
    ("Quad9", "9.9.9.9 149.112.112.112"),
    ("شکن", "178.22.122.100 185.51.200.2"),
    ("رادار بازی", "10.202.10.10 10.202.10.11"),
)
SAMPLE_BYTES = 2 * 1024 * 1024
COMMAND_ENV = {
    **os.environ,
    "LC_ALL": "C",
    "SYSTEMD_COLORS": "0",
    "SYSTEMD_URLIFY": "0",
}


def run(*command, capture=True, timeout=15):
    result = subprocess.run(
        command, env=COMMAND_ENV, text=True, errors="replace",
        capture_output=capture, timeout=timeout,
    )
    if result.returncode:
        detail = (result.stderr or "").strip()
        raise RuntimeError(f"{shlex.join(command)} ({result.returncode}) {detail}".rstrip())
    return result.stdout.strip() if capture else None


def choose(title, labels):
    print(f"\n{title}")
    for number, label in enumerate(labels, 1):
        print(f"  {number}) {label}")
    print("  0) بازگشت / خروج")
    while True:
        answer = input("انتخاب: ").strip()
        if answer == "0" or not answer:
            return None
        if answer.isdecimal() and len(answer) <= 4 and 1 <= int(answer) <= len(labels):
            return int(answer) - 1
        print("شماره‌ای از منو وارد کنید.")


def confirm(prompt):
    return input(f"{prompt} [y/N]: ").strip().lower() in {"y", "yes", "بله"}


def current_file(path):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise RuntimeError(f"فایل عادی نیست: {path}")
    return path.read_bytes() if path.exists() else None


def write_atomic(path, data, metadata=None):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".x2tools-", delete=False) as file:
        temporary = Path(file.name)
        try:
            if metadata is not None:
                shutil.copystat(metadata, temporary)
                stat = metadata.stat()
                os.fchown(file.fileno(), stat.st_uid, stat.st_gid)
            else:
                os.fchmod(file.fileno(), 0o644)
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
            file.close()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def commit(changes, validate=None, after_rollback=None):
    """Keep dated backups and restore written files if validation fails."""
    for path, (original, _) in changes.items():
        if current_file(path) != original:
            raise RuntimeError(f"فایل در حین کار تغییر کرد؛ دوباره تلاش کنید: {path}")
    BACKUPS.mkdir(mode=0o700, parents=True, exist_ok=True)
    backup = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=BACKUPS))
    for path, (original, _) in changes.items():
        if original is not None:
            copy = backup / path.relative_to(path.anchor)
            copy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, copy)
            stat = path.stat()
            os.chown(copy, stat.st_uid, stat.st_gid)
    print(f"مسیر پشتیبان: {backup}", flush=True)

    written = []
    try:
        for path, (original, replacement) in changes.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            write_atomic(path, replacement, path if original is not None else None)
            written.append(path)
        if validate is not None:
            validate()
    except (Exception, KeyboardInterrupt):
        for path in reversed(written):
            original, replacement = changes[path]
            if current_file(path) != replacement:
                raise RuntimeError(f"فایل پس از ثبت تغییر کرده است؛ پشتیبان: {backup}: {path}")
            if original is None:
                path.unlink()
            else:
                write_atomic(path, original, backup / path.relative_to(path.anchor))
        if written:
            print("فایل‌های قبلی بازگردانده شدند.")
            if after_rollback is not None:
                after_rollback()
        raise


def network_profiles():
    if run("systemctl", "is-active", "systemd-networkd") != "active":
        raise RuntimeError("مدیر شبکهٔ systemd-networkd فعال نیست.")
    profiles = {}
    links = json.loads(run("ip", "-details", "-json", "link", "show"))
    for link in links:
        name = link["ifname"]
        if name == "lo":
            continue
        status = run("networkctl", "--no-pager", "status", "--", str(link["ifindex"]))
        match = re.search(r"^\s*Network File:\s+(/\S+\.network)\s*$", status, re.MULTILINE)
        if match:
            profile = Path(match[1])
            profiles.setdefault(profile, []).append(link)
    return profiles


def select_network():
    profiles = network_profiles()
    if not profiles:
        raise RuntimeError("رابطی که با systemd-networkd مدیریت شود پیدا نشد.")
    entries = list(profiles.items())
    labels = [
        f"{', '.join(link['ifname'] for link in links)} — {path.name}"
        for path, links in entries
    ]
    index = choose("پروفایل شبکه (تغییر به همهٔ رابط‌های منطبق با آن اعمال می‌شود):", labels)
    if index is None:
        return None
    profile, links = entries[index]
    if profile.is_relative_to("/run") and not profile.name.startswith("10-netplan-"):
        raise RuntimeError(f"پایداری این پروفایل موقت پس از ریستارت مشخص نیست: {profile}")
    return NETWORK / f"{profile.name}.d", links


def link_mtu(name):
    return int((Path("/sys/class/net") / name / "mtu").read_text())


def save_network(path, content, applied, rollback=None):
    original = current_file(path)
    print(f"فایل تنظیم دائمی: {path}")
    mode = choose("زمان اعمال تنظیمات شبکه:", [
        "ذخیره برای ریستارت بعدی",
        "ذخیره و اعمال همین حالا (ممکن است اتصال SSH قطع شود)",
    ])
    if mode is None:
        return

    def apply():
        run("networkctl", "reload")
        for attempt in range(10):
            if applied():
                return
            if attempt < 9:
                time.sleep(1)
        raise RuntimeError("مقدار مورد انتظار روی رابط‌های شبکه مشاهده نشد.")

    def restore():
        run("networkctl", "reload")
        if rollback is not None:
            rollback()

    if mode == 1 and original == content:
        apply()
    elif original != content:
        commit({path: (original, content)}, apply if mode == 1 else None, restore)
    print("تنظیم دائمی ذخیره شد." if mode == 0 else "تنظیم دائمی ذخیره و اعمال شد.")


def dns_menu():
    if run("systemctl", "is-active", "systemd-resolved") != "active":
        raise RuntimeError("برای تغییر DNS، سرویس systemd-resolved باید فعال باشد.")
    resolv_conf = Path("/etc/resolv.conf").resolve()
    if resolv_conf not in {
        Path("/run/systemd/resolve/stub-resolv.conf"),
        Path("/run/systemd/resolve/resolv.conf"),
        Path("/usr/lib/systemd/resolv.conf"),
    }:
        raise RuntimeError("/etc/resolv.conf به فایل systemd-resolved اشاره نمی‌کند.")
    options = ["ورود دستی IPv4 / IPv6"] + [
        f"{name} — {addresses}" for name, addresses in DEFAULT_RESOLVERS
    ]
    index = choose("DNS سیستم:", options)
    if index is None:
        return
    value = DEFAULT_RESOLVERS[index - 1][1] if index else input("آدرس‌ها با فاصله یا کاما: ")
    if not value.strip():
        return
    addresses = value.replace(",", " ").split()
    servers = list(dict.fromkeys(str(ipaddress.ip_address(address)) for address in addresses))
    if not servers:
        raise ValueError("حداقل یک آدرس DNS وارد کنید.")
    if any("%" in server for server in servers):
        raise ValueError("آدرس IPv6 را بدون پسوند رابط وارد کنید.")
    selection = select_network()
    if selection is None:
        return
    directory, links = selection
    print("DNS انتخابی:", " ".join(servers))
    content = (
        f"[Network]\nDNS=\nDNS={' '.join(servers)}\nDomains=~.\n"
        "\n[DHCPv4]\nUseDNS=no\n\n[DHCPv6]\nUseDNS=no\n\n[IPv6AcceptRA]\nUseDNS=no\n"
    )

    def applied():
        for link in links:
            result = run("resolvectl", "dns", str(link["ifindex"]))
            live = result.partition(":")[2].split()
            if live != servers:
                return False
        return True

    save_network(directory / "zz-x2tools-dns.conf", content.encode(), applied)


def mtu_menu():
    selection = select_network()
    if selection is None:
        return
    directory, links = selection
    before = {link["ifname"]: link_mtu(link["ifname"]) for link in links}
    print("MTU فعلی:", ", ".join(f"{name}={value}" for name, value in before.items()))
    minimum = max(1280, *(link.get("min_mtu", 0) for link in links))
    maximum = min(65535, *(link.get("max_mtu") or 65535 for link in links))
    value = input(f"MTU جدید ({minimum} تا {maximum})؛ ورودی خالی برای بازگشت: ").strip()
    if not value:
        return
    if not value.isdecimal() or len(value) > 5 or not minimum <= int(value) <= maximum:
        raise ValueError("MTU خارج از محدوده است.")
    mtu = int(value)
    content = f"[Link]\nMTUBytes={mtu}\n\n[DHCPv4]\nUseMTU=no\n".encode()

    def rollback():
        for name, previous in before.items():
            if link_mtu(name) != previous:
                run("ip", "link", "set", "dev", name, "mtu", str(previous))

    save_network(
        directory / "zz-x2tools-mtu.conf", content,
        lambda: all(link_mtu(name) == mtu for name in before), rollback,
    )


def mirror_catalog(distro, arch):
    root = "debian" if distro == "debian" else "ubuntu"
    iran = [
        ("ArvanCloud", f"https://mirror.arvancloud.ir/{root}"),
        ("IranServer", f"https://mirror.iranserver.com/{root}"),
    ]
    if distro == "debian":
        foreign = [
            ("Debian CDN", "https://deb.debian.org/debian"),
            ("Debian Archive", "https://ftp.debian.org/debian"),
        ]
    elif arch in {"amd64", "i386"}:
        foreign = [
            ("Ubuntu Archive", "https://archive.ubuntu.com/ubuntu"),
            ("Kernel.org", "https://mirrors.edge.kernel.org/ubuntu"),
        ]
    else:
        foreign = [
            ("Ubuntu Ports", "https://ports.ubuntu.com/ubuntu-ports"),
            ("Ubuntu Ports / Berkeley", "https://mirrors.ocf.berkeley.edu/ubuntu-ports"),
        ]
    return iran, foreign


def measure_mirror(base, codename, arch):
    for extension, magic in (("xz", b"\xfd7zXZ\x00"), ("gz", b"\x1f\x8b")):
        url = f"{base}/dists/{codename}/main/binary-{arch}/Packages.{extension}"
        started = time.monotonic()
        with subprocess.Popen(
            ["curl", "-q", "--fail", "--silent", "--location", "--proto", "=http,https",
             "--proto-redir", "=http,https", "--connect-timeout", "4", "--max-time", "12",
             "--range", f"0-{SAMPLE_BYTES - 1}", "--", url],
            stdout=subprocess.PIPE,
        ) as process:
            try:
                sample = process.stdout.read(SAMPLE_BYTES)
                elapsed = time.monotonic() - started
                if len(sample) == SAMPLE_BYTES:
                    success = True
                else:
                    success = process.wait() == 0
                if success and sample.startswith(magic):
                    return len(sample), elapsed
            finally:
                if process.poll() is None:
                    process.kill()
    return None


def archive_uri(distro, uri, mirrors):
    url = urlsplit(uri)
    if url.scheme not in {"http", "https"} or not url.hostname:
        return False
    source = (url.hostname, url.path.rstrip("/"))
    if source in mirrors:
        return True
    host, path = source
    if distro == "ubuntu":
        return (
            (path == "/ubuntu" and (host == "archive.ubuntu.com" or host.endswith(".archive.ubuntu.com")))
            or (path == "/ubuntu-ports" and host == "ports.ubuntu.com")
        )
    return path == "/debian" and (
        host in {"deb.debian.org", "ftp.debian.org"} or re.fullmatch(r"ftp\.[a-z0-9]+\.debian\.org", host) is not None
    )


LIST_ENTRY = re.compile(
    r"^([ \t]*deb(?:-src)?[ \t]+(?:\[[^\]\n]*\][ \t]+)?)(\S+)([ \t]+)(\S+)",
    re.MULTILINE,
)


def switch_apt_sources(text, extension, eligible, replace_uri):
    if extension == ".list":
        def replace_entry(match):
            prefix, uri, spacing, suite = match.groups()
            return f"{prefix}{replace_uri(uri)}{spacing}{suite}" if suite in eligible else match[0]

        return LIST_ENTRY.sub(replace_entry, text)

    def field(name, stanza):
        return re.search(
            rf"^{name}:[^\n]*(?:(?:\n\#[^\n]*)*\n[ \t]+[^\n]*)*",
            stanza, re.MULTILINE | re.IGNORECASE,
        )

    def values(match):
        body = match[0].partition(":")[2]
        return " ".join(line for line in body.split("\n") if not line.startswith("#")).split()

    def set_suites(stanza, match, suites):
        comments = [line for line in match[0].split("\n") if line.startswith("#")]
        replacement = "\n".join([f"Suites: {' '.join(suites)}", *comments])
        return stanza[:match.start()] + replacement + stanza[match.end():]

    def replace_stanza(stanza):
        enabled = field("Enabled", stanza)
        suites_field = field("Suites", stanza)
        uris_field = field("URIs", stanza)
        if not (suites_field and uris_field):
            return stanza
        if enabled and [value.lower() for value in values(enabled)] == ["no"]:
            return stanza
        suites = values(suites_field)
        target = [suite for suite in suites if suite in eligible]
        if not target:
            return stanza
        header, _, uris = uris_field[0].partition(":")
        updated = "\n".join(
            line if line.startswith("#") else re.sub(r"\S+", lambda match: replace_uri(match[0]), line)
            for line in uris.split("\n")
        )
        if updated == uris:
            return stanza
        revised = stanza[:uris_field.start()] + f"{header}:{updated}" + stanza[uris_field.end():]
        other = [suite for suite in suites if suite not in eligible]
        if not other:
            return revised
        # A combined deb822 stanza can serve both archive and security suites.
        unchanged = set_suites(stanza, suites_field, other)
        changed = set_suites(revised, field("Suites", revised), target).rstrip("\n")
        return f"{changed}\n\n{unchanged}"

    return "".join(
        part if index % 2 else replace_stanza(part)
        for index, part in enumerate(re.split(r"(\n(?:[ \t]*\n)+)", text))
    )


def change_mirror(distro, codename, selected, candidates):
    known = {(urlsplit(url).hostname, urlsplit(url).path) for _, url in candidates}
    security = {"security.ubuntu.com", "security.debian.org"}
    eligible = {codename, *(f"{codename}-{suffix}" for suffix in ("updates", "backports", "proposed", "proposed-updates"))}

    def replace_uri(uri):
        if urlsplit(uri).hostname not in security and archive_uri(distro, uri, known):
            return selected + ("/" if uri.endswith("/") else "")
        return uri

    changes = {}
    paths = [APT / "sources.list", *sorted((APT / "sources.list.d").glob("*"))]
    for path in paths:
        if not re.fullmatch(r"[a-zA-Z0-9_.-]+\.(list|sources)", path.name) or not path.is_file():
            continue
        original = path.read_bytes()
        raw_text = original.decode("utf-8", errors="surrogateescape")
        text = raw_text.replace("\r\n", "\n")
        updated = switch_apt_sources(text, path.suffix, eligible, replace_uri)
        if updated != text:
            if "\r\n" in raw_text:
                updated = updated.replace("\n", "\r\n")
            changes[path] = (original, updated.encode("utf-8", errors="surrogateescape"))
    if not changes:
        print("مخزن اصلی قابل تغییر پیدا نشد یا میرور فعلی همین است.")
        return

    print(f"میرور انتخابی: {selected}\nفایل‌ها:")
    for path in changes:
        print(f"  {path}")
    if confirm("میرور تغییر کند و فهرست بسته‌ها به‌روز شود؟"):
        commit(changes, lambda: run(
            "apt-get", "-o", "APT::Update::Error-Mode=any", "-o", "Acquire::Retries=0",
            "-o", "APT::Get::List-Cleanup=false",
            "-o", "Acquire::http::Timeout=15", "-o", "Acquire::https::Timeout=15",
            "update", capture=False, timeout=300,
        ))
        print("میرور دائمی ثبت شد و فهرست بسته‌ها به‌روز شد.")


def mirror_menu(distro, codename):
    if shutil.which("curl") is None:
        raise RuntimeError("برای تست دانلود، دستور curl باید نصب باشد.")
    arch = run("dpkg", "--print-architecture")
    if not all(re.fullmatch(r"[a-z0-9-]+", value) for value in (codename, arch)):
        raise RuntimeError("نام نسخه یا معماری APT مشخص نیست.")
    iran, foreign = mirror_catalog(distro, arch)
    group = choose("دستهٔ میرورها:", ["ایرانی", "خارجی", "همه (مقایسهٔ ایرانی و خارجی)"])
    if group is None:
        return
    candidates = [iran, foreign, iran + foreign][group]
    print(f"\nتست دانلود فهرست واقعی بسته‌ها: {codename} / {arch} (حداکثر ۲ MiB از هر میرور)")
    results = []
    for name, url in candidates:
        print(f"  {name} — {url}", flush=True)
        sample = measure_mirror(url, codename, arch)
        if sample is None:
            print("    دانلود معتبر در زمان آزمون دریافت نشد.")
            continue
        size, elapsed = sample
        speed = size / (1024 * 1024 * elapsed)
        print(f"    {speed:.2f} MiB/s | {size / 1024:.0f} KiB | {elapsed:.2f} s")
        results.append((speed, name, url))
    if not results:
        return
    results.sort(reverse=True)
    index = choose("اعمال میرور (مرتب‌شده بر اساس سرعت):", [
        f"{name} — {speed:.2f} MiB/s" for speed, name, _ in results
    ])
    if index is not None:
        change_mirror(distro, codename, results[index][2], iran + foreign)


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    if not sys.platform.startswith("linux") or os.geteuid() != 0:
        raise RuntimeError("روی سرور Ubuntu یا Debian با sudo python3 x2tools.py اجرا کنید.")
    release = {}
    for line in Path("/etc/os-release").read_text().splitlines():
        key, separator, value = line.partition("=")
        if separator and key in {"ID", "VERSION_CODENAME"}:
            release[key] = value.strip("'\"")
    distro = release.get("ID")
    codename = release.get("VERSION_CODENAME", "")
    if distro not in {"ubuntu", "debian"}:
        raise RuntimeError("این اسکریپت برای Ubuntu و Debian است.")

    import fcntl
    with open("/run/lock/x2tools.lock", "a", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("یک نمونهٔ دیگر از X2Tools در حال اجراست.") from None
        actions = [dns_menu, lambda: mirror_menu(distro, codename), mtu_menu]
        while True:
            index = choose(f"X2Tools | {distro} {codename}", [
                "تغییر DNS (آماده یا دستی)",
                "تست سرعت و تغییر میرور APT",
                "تغییر MTU شبکه",
            ])
            if index is None:
                return
            try:
                actions[index]()
            except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
                print(f"خطا: {error}", file=sys.stderr)
            except KeyboardInterrupt:
                print("\nعملیات لغو شد.")


if __name__ == "__main__":
    try:
        main()
    except (EOFError, KeyboardInterrupt):
        print()
    except (OSError, RuntimeError) as error:
        sys.exit(f"خطا: {error}")
