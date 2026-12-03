#!/usr/bin/env python3
"""Register honk's TCX kernel symbols so make defconfig keeps them.

OpenWrt drops unknown CONFIG_KERNEL_* options at defconfig: kconfig silently
discards a symbol whose dependencies cannot be satisfied. The symbols honk
needs therefore have to be declared in config/Config-kernel.in first, then
selected in .config, and only then does include/kernel-defaults.mk hand them to
Linux. The same three phases are what the workflow calls.

The ARM32 compatibility layer that used to live here (COMPAT plus the SysV IPC
and namespace set) was removed: it existed only so zte-mesh could exec the
vendor's 32-bit ARM daemon, and no build in this repository selects that
package.

COMPAT comes back, but only for the N60 Pro profiles: zte-mesh still execs the
vendor's 32-bit ARM daemon there, in its master/controller role (no radio
hardware involved). The SysV IPC and namespace set stay out of this file — the
KERNEL_* defaults in config/Config-kernel.in already switch them on. The gate is
the WRT_CONFIG environment variable the workflow exports to every step, so every
other profile keeps byte-identical output.

CONFIG_COMPAT_32BIT_TIME is the one that actually breaks the box: without it the
compat futex syscall is missing, futex_wait returns ENOSYS, and the vendor
daemon's libc turns that into SIGABRT. The rest of the set either follows COMPAT
(ALIGNMENT_FIXUPS) or has to be pinned off where the vendor blob assumes a layout
the current kernel no longer ships (ARMV8_DEPRECATED, COMPAT_VDSO,
SHADOW_CALL_STACK, and the 11-bit compat mmap randomisation).
"""
import argparse
import os
from pathlib import Path
import re


# honk (Rust + eBPF transparent proxy) attaches through TCX. NET_XGRESS is a
# hidden option selected by NET_CLS_ACT, which generic config leaves off, so
# both have to be opened. ramips still ships an older kernel and is skipped.
TCX = ("NET_CLS_ACT", "NET_XGRESS")

# The 32-bit ARM compat ABI layer, needed by the daemon zte-mesh runs in its
# sandbox. Each entry is (symbol, Kconfig type, value this build wants); the type
# is what the symbol gets declared with in config/Config-kernel.in.
COMPAT_OPTIONS = (
    ("COMPAT", "bool", "y"),
    ("COMPAT_ALIGNMENT_FIXUPS", "bool", "y"),
    ("COMPAT_32BIT_TIME", "bool", "y"),
    ("ARMV8_DEPRECATED", "bool", "n"),
    ("COMPAT_VDSO", "bool", "n"),
    ("SHADOW_CALL_STACK", "bool", "n"),
    ("ARCH_MMAP_RND_COMPAT_BITS", "int", "11"),
)
COMPAT_SYMBOLS = tuple(symbol for symbol, _, _ in COMPAT_OPTIONS)
# Every symbol above is registered, but only these two have to be provably on in
# the compiled kernel: the rest are deliberately off or merely follow COMPAT.
COMPAT_REQUIRED = ("COMPAT", "COMPAT_32BIT_TIME")
COMPAT_CONFIGS = ("N60-Pro-512M-WIFI-YES", "N60-Pro-512M-WIFI-NO")


def set_symbols(text, symbols, prefix="CONFIG_", value="y", values=None):
    """Rewrite each symbol to the wanted value, dropping any stale line first."""
    for symbol in symbols:
        name = prefix + symbol
        wanted = (values or {}).get(symbol, value)
        text = re.sub(r"^(?:# )?" + name + r"(?:=.*| is not set)\n?", "", text, flags=re.M)
        text += (f"# {name} is not set" if wanted == "n" else f"{name}={wanted}") + "\n"
    return text


def check(text, symbols, label):
    missing = ["CONFIG_" + symbol + "=y" for symbol in symbols
               if not re.search(r"^CONFIG_" + symbol + r"=y$", text, re.M)]
    if missing:
        raise SystemExit("::error::" + label + " missing " + ", ".join(missing))


def kernel_option(symbol, kind, default):
    text = f"\nconfig KERNEL_{symbol}\n\t{kind}\n"
    return text + f"\tdefault {default}\n"


def tcx_wanted(root):
    """honk needs TCX; ramips (mt7621 included) still ships an older kernel."""
    config = root / ".config"
    if not config.exists():
        return False
    text = config.read_text(encoding="utf-8", errors="replace")
    return not re.search(r"^CONFIG_TARGET_ramips(?:=|_)", text, re.M)


def compat_wanted(env=None):
    """COMPAT is registered for the N60 Pro profiles only (zte-mesh master role)."""
    return (os.environ if env is None else env).get("WRT_CONFIG", "") in COMPAT_CONFIGS


def as_options(items):
    """Accept plain symbol names (bool, y) and (symbol, type, value) triples."""
    for item in items:
        yield (item, "bool", "y") if isinstance(item, str) else item


def register_options(root, items):
    """Declare KERNEL_<symbol> in config/Config-kernel.in, then select it in .config.

    Declaring first is what keeps make defconfig from dropping the option: kconfig
    discards a symbol it cannot resolve. A symbol that is already declared stays
    untouched, so the file never grows a second definition of the same config
    (kconfig rejects duplicates outright).
    """
    options = list(as_options(items))
    path = root / "config/Config-kernel.in"
    text = path.read_text(encoding="utf-8")
    for symbol, kind, value in options:
        if not re.search(r"^\s*(?:menu)?config KERNEL_" + symbol + r"\s*$", text, re.M):
            text += kernel_option(symbol, kind, value)
    path.write_text(text, encoding="utf-8", newline="\n")
    config = root / ".config"
    names = tuple(symbol for symbol, _, _ in options)
    values = {symbol: value for symbol, _, value in options}
    selections = set_symbols(config.read_text(encoding="utf-8"), names, "CONFIG_KERNEL_",
                             values=values)
    config.write_text(selections, encoding="utf-8", newline="\n")


def configure_tcx(root):
    register_options(root, TCX)


def configure_compat(root):
    register_options(root, COMPAT_OPTIONS)


def report(text, symbols):
    """Print what the config actually carries, so a failure is diagnosable."""
    for symbol in symbols:
        found = re.search(
            r"^(?:CONFIG_" + symbol + r"=.*|# CONFIG_" + symbol + r" is not set)$", text, re.M)
        print("  " + symbol + " -> " + (found.group(0) if found else "absent"), flush=True)


def verify_tcx(root, phase):
    compat = COMPAT_SYMBOLS if compat_wanted() else ()
    if phase == "verify":
        selections = (root / ".config").read_text(encoding="utf-8").replace("CONFIG_KERNEL_", "CONFIG_")
        check(selections, TCX, "honk TCX kernel selections")
        if compat:
            print("N60 Pro COMPAT selections in .config:", flush=True)
            report(selections, compat)
            check(selections, COMPAT_REQUIRED, "N60 Pro zte-mesh COMPAT kernel selection")
        return
    configs = sorted(root.glob("build_dir/target-*/linux-*/linux-*/.config"))
    if not configs:
        raise SystemExit("::error::No compiled Linux .config found for honk TCX verification")
    for path in configs:
        text = path.read_text(encoding="utf-8")
        check(text, TCX, str(path))
        if compat:
            print("N60 Pro COMPAT symbols in " + str(path) + ":", flush=True)
            report(text, compat)
            check(text, COMPAT_REQUIRED, str(path))
        print("Verified honk TCX:", path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("configure", "verify", "verify-kernel"))
    args = parser.parse_args()
    root = Path.cwd()
    compat = compat_wanted()
    if not tcx_wanted(root) and not compat:
        print("honk TCX layer skipped: ramips target keeps its own kernel")
        return
    if args.phase == "configure":
        if tcx_wanted(root):
            configure_tcx(root)
        if compat:
            configure_compat(root)
            print("Registered N60 Pro COMPAT kernel symbols: "
                  "zte-mesh runs the vendor's 32-bit ARM daemon")
        return
    verify_tcx(root, args.phase)


if __name__ == "__main__":
    main()
