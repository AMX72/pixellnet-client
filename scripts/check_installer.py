#!/usr/bin/env python3
"""Gates for installer/pixellnet.iss (T-027, finding of test run 3, 08.12.2026).

Why: on 08.12 the silent installer (/VERYSILENT /SUPPRESSMSGBOXES) exited with code 5 because
pixellnet.exe was started again (explorer.exe) in the middle of the file copy; the old script
closed the app only once, in InitializeSetup. These gates keep the fix from being lost:

  * the app is closed again in PrepareToInstall, at the start of ssInstall, before every copied
    file (BeforeInstall on the [Files] entry) and by a timer that runs from ssInstall to
    ssPostInstall (it fires inside Inno's wait for a busy file, i.e. it is the "retry");
  * the hidden (not present) "sing-tun Tunnel" adapters of the killed app are removed after the files are copied
    (W-1, 15.12.2026): pnputil /enum-devices /disconnected + /problem, then /remove-device - only devices whose GUID is
    computed (sing-tun formula) from OUR adapter names tun0 / pixellnet-tun, never "happ", never a working adapter, never
    another client's "sing-tun Tunnel"; the old Get-NetAdapter | Remove-NetAdapter line (it never worked) must not come back;
  * [UninstallRun] (autostart task, DNS rule) and the "run after install" entry are still there;
  * no restartreplace on app files, AppMutex not set (see the comment in [Setup]);
  * [Code] has balanced begin/end and ASCII-only string literals (the file has no BOM).

If ISCC.exe is found (PATH or the default Inno Setup 6 folders) the script is also compiled
against a dummy source folder - that is the local syntax check. Without ISCC only the gates run;
the real compile is done by CI (.github/workflows/build-windows.yml).

Usage:  python scripts/check_installer.py [path/to/pixellnet.iss] [--iscc=PATH] [--require-iscc]
        (ISCC is also taken from the ISCC environment variable; CI image: Inno Setup 6.7.1)
Exit:   0 - all gates passed (and compile passed or was skipped), 1 - a gate or the compile
        failed, 2 - --require-iscc was given and ISCC was not found.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_ISS = ROOT / "installer" / "pixellnet.iss"


# ---------------------------------------------------------------- reading the script

def read_iss(path):
    return Path(path).read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")


def split_sections(text):
    """{'setup': [lines], 'files': [...], ...}; lines of ini sections without ';' comments,
    [Code] kept as is."""
    sections, current = {}, None
    for line in text.split("\n"):
        m = re.match(r"^\s*\[([A-Za-z]+)\]\s*$", line)
        if m:
            current = m.group(1).lower()
            sections.setdefault(current, [])
            continue
        if current is None:
            continue
        if current != "code" and line.lstrip().startswith(";"):
            continue
        sections[current].append(line)
    return sections


def scan_pascal(src, blank_strings):
    """Same-length copy of Pascal Script source with comments blanked (and string contents
    blanked if blank_strings). Newlines are kept, so positions of both variants line up."""
    out, i, n = [], 0, len(src)

    def blank(chunk):
        return "".join(ch if ch == "\n" else " " for ch in chunk)

    while i < n:
        c = src[i]
        if c == "'":
            j = i + 1
            while j < n:
                if src[j] == "'":
                    if j + 1 < n and src[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            chunk = src[i:j + 1]
            out.append(blank(chunk) if blank_strings else chunk)
            i = j + 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(blank(src[i:j]))
            i = j
        elif c == "{":
            j = src.find("}", i)
            j = n - 1 if j < 0 else j
            out.append(blank(src[i:j + 1]))
            i = j + 1
        elif src.startswith("(*", i):
            j = src.find("*)", i)
            j = n - 2 if j < 0 else j
            out.append(blank(src[i:j + 2]))
            i = j + 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


OPEN_TOKENS = ("begin", "case", "try", "record")


def find_body(code_nostr, code_str, name):
    """Text (strings kept) of the begin..end body of function/procedure `name`, or None."""
    m = re.search(r"(?im)^[ \t]*(?:function|procedure)\s+" + re.escape(name) + r"\b", code_nostr)
    if not m:
        return None
    b = re.compile(r"\bbegin\b", re.I).search(code_nostr, m.end())
    if not b:
        return None
    depth = 0
    for t in re.finditer(r"\b(begin|case|try|record|end)\b", code_nostr[b.start():], re.I):
        word = t.group(1).lower()
        depth += 1 if word in OPEN_TOKENS else -1
        if depth == 0:
            return code_str[b.start():b.start() + t.end()]
    return None


# ---------------------------------------------------------------- gates

def run_gates(iss_path):
    text = read_iss(iss_path)
    sec = split_sections(text)
    results = []

    def gate(name, ok, detail=""):
        results.append((name, bool(ok), detail))

    code_raw = "\n".join(sec.get("code", []))
    code_nostr = scan_pascal(code_raw, True)
    code_str = scan_pascal(code_raw, False)
    body = lambda n: find_body(code_nostr, code_str, n)  # noqa: E731

    # [Setup]
    setup = {}
    for line in sec.get("setup", []):
        m = re.match(r"^\s*([A-Za-z]+)\s*=\s*(.*?)\s*$", line)
        if m:
            setup[m.group(1)] = m.group(2)
    gate("[Setup] CloseApplications=force", setup.get("CloseApplications") == "force", setup.get("CloseApplications"))
    gate("[Setup] RestartApplications=no", setup.get("RestartApplications") == "no", setup.get("RestartApplications"))

    # [Files]
    files_lines = [l for l in sec.get("files", []) if l.strip()]
    app_entry = next((l for l in files_lines if "{#SourceDir}" in l), "")
    gate("[Files] has the app entry ({#SourceDir})", bool(app_entry))
    gate("[Files] no restartreplace flag (half-new files until reboot)", not any("restartreplace" in l.lower() for l in files_lines))
    mb = re.search(r"BeforeInstall:\s*(\w+)", app_entry)
    guard = mb.group(1) if mb else None
    gate("[Files] app entry has BeforeInstall", bool(guard))
    guard_body = body(guard) if guard else None
    gate("BeforeInstall procedure exists in [Code]", guard_body is not None, guard)
    gate("BeforeInstall procedure closes the app (calls KillApp)", guard_body is not None and re.search(r"\bKillApp\b", guard_body))

    # closing routine
    exe_define = re.search(r'(?m)^\s*#define\s+AppExecutable\s+"([^"]+)"', text)
    const_exe = re.search(r"(?i)\bAppProcessName\s*=\s*'([^']+)'", code_str)
    gate("AppProcessName equals #define AppExecutable",
         exe_define and const_exe and exe_define.group(1).lower() == const_exe.group(1).lower(),
         f"{exe_define.group(1) if exe_define else None} / {const_exe.group(1) if const_exe else None}")
    kill = body("KillApp")
    gate("KillApp runs taskkill /F /IM <AppProcessName>",
         kill is not None and "taskkill" in kill and "'/F /IM '" in kill and re.search(r"\bAppProcessName\b", kill))
    wait = body("CloseAppAndWait")
    gate("CloseAppAndWait repeats KillApp until nothing is left",
         wait is not None and re.search(r"\bwhile\s+KillApp\b", wait))

    # the three closing points
    init = body("InitializeSetup")
    gate("InitializeSetup exists and ends with Result := True", init is not None and re.search(r"Result\s*:=\s*True", init))
    gate("InitializeSetup closes the app", init is not None and re.search(r"\bCloseAppAndWait\b", init))
    gate("[Code] has no Get-NetAdapter / Remove-NetAdapter (it never worked: not-present devices are invisible to it, "
         "and Remove-NetAdapter does not exist on Windows 10)",
         not re.search(r"Get-NetAdapter|Remove-NetAdapter", code_str))
    prep = body("PrepareToInstall")
    gate("PrepareToInstall closes the app again", prep is not None and re.search(r"\bCloseAppIfRunning\b", prep))
    gate("PrepareToInstall does not block the install (Result := '')",
         prep is not None and re.search(r"Result\s*:=\s*''", prep))
    step = body("CurStepChanged")
    gate("CurStepChanged(ssInstall) closes the app right before the copy and starts the timer",
         step is not None and re.search(r"ssInstall\s+then\s+begin\s+CloseAppIfRunning\b[^;]*;\s*StartGuardTimer\b", step, re.S))
    gate("CurStepChanged(ssPostInstall) stops the timer (it must not kill the app started after install)",
         step is not None and re.search(r"ssPostInstall\s+then\s+begin\s+StopGuardTimer\b", step, re.S))
    deinit = body("DeinitializeSetup")
    gate("DeinitializeSetup stops the timer (aborted install)", deinit is not None and re.search(r"\bStopGuardTimer\b", deinit))

    # hidden (not present) adapters of the killed app (W-1)
    gate("CurStepChanged(ssPostInstall) removes the hidden sing-tun adapters AFTER stopping the timer (RemoveStaleTunDevices)",
         step is not None and re.search(r"ssPostInstall\s+then\s+begin\s+StopGuardTimer\b[^;]*;.*?\bRemoveStaleTunDevices\b", step, re.S))
    stale = body("RemoveStaleTunDevices")
    gate("RemoveStaleTunDevices lists Net devices with pnputil: /enum-devices /disconnected and /problem, /class Net",
         stale is not None and all(t in stale for t in ("/enum-devices ", "'/disconnected'", "'/problem'", "/class Net")))
    gate("RemoveStaleTunDevices removes only what ParseStaleTunIds found (pnputil /remove-device, Ids[I]; the only /remove-device in [Code])",
         stale is not None and "ParseStaleTunIds" in stale
         and re.search(r"RunPnputil\(Pnputil,\s*'/remove-device \"'\s*\+\s*Ids\[I\]\s*\+\s*'\"'", stale)
         and code_str.count("/remove-device") == 1)
    gate("RemoveStaleTunDevices calls the 64-bit pnputil ({sys}, EnableFsRedirection off and restored in finally)",
         stale is not None and "{sys}" in stale and "FileExists(Pnputil)" in stale and re.search(r"EnableFsRedirection\(False\)", stale)
         and re.search(r"finally\s+if\s+IsWin64\s+then\s+EnableFsRedirection\(RedirectionWas\)", stale, re.S | re.I))
    add_id = body("AddStaleTunId")
    gate("AddStaleTunId takes only sing-tun devices and never a Happ one",
         add_id is not None and re.search(r"not\s+IsTun", add_id) and re.search(r"\bIsHapp\b", add_id))
    parse = body("ParseStaleTunIds")
    tun_const = re.search(r"(?i)\bTunDescriptionUpper\s*=\s*'([^']+)'", code_str)
    gate("ParseStaleTunIds matches the description 'sing-tun Tunnel' (upper case) and marks 'HAPP' blocks",
         parse is not None and tun_const and tun_const.group(1) == "SING-TUN TUNNEL"
         and "TunDescriptionUpper" in parse and "'HAPP'" in parse)
    gate("AddStaleTunId takes only devices of OUR adapter names (not IsOwnTunDevice(Id) -> Exit)",
         add_id is not None and re.search(r"if\s+not\s+IsOwnTunDevice\(Id\)\s+then\s+Exit\b", add_id))
    own0 = re.search(r"(?i)\bOwnTunName0\s*=\s*'([^']*)'", code_str)
    own1 = re.search(r"(?i)\bOwnTunName1\s*=\s*'([^']*)'", code_str)
    gate("Our adapter names are exactly tun0 and pixellnet-tun (NOT sing-tun, NOT tun1...: other clients use them; a new name of the app "
         "must be added here, in tun_cleanup_service.dart and in this gate)",
         own0 and own1 and (own0.group(1), own1.group(1)) == ("tun0", "pixellnet-tun") and len(re.findall(r"(?i)\bOwnTunName\d+\s*=", code_str)) == 2,
         f"{own0.group(1) if own0 else None} / {own1.group(1) if own1 else None}")
    wguid = body("WintunGuid")
    gate("WintunGuid = MD5('wintun' + Name) read as a GUID in memory: first three fields little-endian (sing-tun generateGUIDByDeviceName)",
         wguid is not None and "GetMD5OfString('wintun' + Name)" in wguid
         and "Copy(H, 7, 2) + Copy(H, 5, 2) + Copy(H, 3, 2) + Copy(H, 1, 2)" in wguid
         and "Copy(H, 11, 2) + Copy(H, 9, 2)" in wguid and "Copy(H, 15, 2) + Copy(H, 13, 2)" in wguid
         and "Copy(H, 17, 4)" in wguid and "Copy(H, 21, 12)" in wguid)
    is_own = body("IsOwnTunDevice")
    gate("IsOwnTunDevice compares the GUID part of the instance ID (Copy(Id, 12, 38)) with WintunGuid of both our names and nothing else",
         is_own is not None and "Copy(Id, 12, 38)" in is_own and "WintunGuid(OwnTunName0)" in is_own
         and "WintunGuid(OwnTunName1)" in is_own and is_own.count("WintunGuid(") == 2 and "CompareText" in is_own)
    find_id = body("FindTunInstanceId")
    gate("FindTunInstanceId reads only SWD\\WINTUN\\{GUID} (49 characters, any letter case)",
         find_id is not None and "'SWD\\WINTUN\\{'" in find_id and "Uppercase(" in find_id and "49" in find_id and "P + 48" in find_id)
    runner = body("RunPnputil")
    gate("RunPnputil starts pnputil through cmd with the output redirected to a file (the output is localized, only the IDs are read)",
         runner is not None and "{cmd}" in runner and "2>&1" in runner and "Exec(" in runner)

    # timer (retry inside Inno's wait for a busy file)
    timer_proc = body("GuardTimerProc")
    gate("GuardTimerProc closes the app (calls KillApp) only if the exe is in use (AppIsRunning)",
         timer_proc is not None and re.search(r"\bKillApp\b", timer_proc) and re.search(r"\bAppIsRunning\b", timer_proc))
    gate("BeforeInstall procedure checks AppIsRunning before KillApp (taskkill is slow: ~1 s per call on a test PC)",
         guard_body is not None and re.search(r"\bAppIsRunning\b", guard_body) and guard_body.index("AppIsRunning") < guard_body.index("KillApp"))
    running = body("AppIsRunning")
    gate("AppIsRunning tests the lock on the exe in {app} (CreateFileW, GENERIC_WRITE), not a process name",
         running is not None and "CreateFileW(" in running and "$40000000" in running and "{app}" in running and "FileExists" in running)
    start_t = body("StartGuardTimer")
    gate("StartGuardTimer uses SetTimer + CreateCallback(@GuardTimerProc)",
         start_t is not None and "SetTimer(" in start_t and "CreateCallback(@GuardTimerProc)" in start_t)
    stop_t = body("StopGuardTimer")
    gate("StopGuardTimer uses KillTimer", stop_t is not None and "KillTimer(" in stop_t)
    gate("KillApp is protected against nested calls (KillBusy)",
         kill is not None and re.search(r"\bKillBusy\b", kill) and "finally" in kill.lower())

    # things that must not be broken
    unrun = "\n".join(sec.get("uninstallrun", []))
    gate("[UninstallRun] still removes the autostart task",
         re.search(r"/Delete /TN \"\"PIXELLNET Autostart\"\"", unrun))
    gate("[UninstallRun] still removes the DNS (NRPT) rule", "Remove-DnsClientNrptRule" in unrun)
    run = "\n".join(sec.get("run", []))
    gate("[Run] still starts the app after install (postinstall, skipifsilent)",
         "postinstall" in run and "skipifsilent" in run and "{app}" in run)

    # Pascal sanity (no ISCC needed)
    opens = len(re.findall(r"\b(?:begin|case|try|record)\b", code_nostr, re.I))
    closes = len(re.findall(r"\bend\b", code_nostr, re.I))
    gate("[Code] begin/case/try/record count equals end count", opens == closes, f"{opens} vs {closes}")
    non_ascii = sorted({ch for ch in code_str if ord(ch) > 127})
    gate("[Code] has only ASCII outside comments (the file has no BOM)", not non_ascii, "".join(non_ascii))
    # Types of Inno Setup 7 / the main branch of the examples that Inno Setup 6 (6.7.1 on the CI image) does not know:
    # CI run 48058916790 failed with "Unknown type 'NativeInt'". Use Longword / Longint / Integer / Bool as in the
    # Examples\CodeDll.iss of the SAME version.
    bad_types = sorted({m.group(0) for m in re.finditer(r"\b(?:NativeInt|NativeUInt|UINT_PTR|UINT|DWORD|HWND)\b", code_nostr)})
    gate("[Code] uses only types known to Inno Setup 6 (no NativeInt, UINT_PTR, UINT, DWORD, HWND)", not bad_types, ", ".join(bad_types))
    for name in ("KillApp", "CloseAppAndWait", "CloseAppIfRunning", "AppIsRunning", "GuardAppBeforeFile", "GuardTimerProc", "StartGuardTimer", "StopGuardTimer",
                 "RunPnputil", "FindTunInstanceId", "AddStaleTunId", "ParseStaleTunIds", "RemoveStaleTunDevices", "WintunGuid", "IsOwnTunDevice"):
        gate(f"[Code] defines {name}", body(name) is not None)

    return results


# ---------------------------------------------------------------- compile (only if ISCC exists)

def find_iscc(explicit=None):
    """--iscc=PATH, then the ISCC environment variable, then PATH, then the default Inno Setup 6 folders."""
    for cand in (
        explicit,
        os.environ.get("ISCC"),
        shutil.which("iscc"),
        shutil.which("ISCC.exe"),
        r"C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        r"C:\Program Files\Inno Setup 6\ISCC.exe",
    ):
        if cand and Path(cand).is_file():
            return cand
    return None


def compile_iss(iscc, iss_path):
    with tempfile.TemporaryDirectory() as tmp:
        src, out = Path(tmp) / "src", Path(tmp) / "out"
        (src / "data").mkdir(parents=True)
        out.mkdir()
        (src / "pixellnet.exe").write_bytes(b"MZ dummy")
        (src / "data" / "x.bin").write_bytes(b"x")
        cmd = [iscc, "/Q", f"/DSourceDir={src}", f"/DOutputDir={out}", "/DAppVersion=0.0.0-check", str(iss_path)]
        r = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
        return r.returncode, (r.stdout or "") + (r.stderr or "")


def main(argv):
    try:
        sys.stdout.reconfigure(errors="replace")
    except Exception:
        pass
    args = [a for a in argv[1:] if not a.startswith("--")]
    require_iscc = "--require-iscc" in argv
    explicit_iscc = next((a.split("=", 1)[1] for a in argv[1:] if a.startswith("--iscc=")), None)
    iss = Path(args[0]) if args else DEFAULT_ISS
    if not iss.is_file():
        print(f"FAIL: {iss} not found")
        return 1

    failed = 0
    for name, ok, detail in run_gates(iss):
        print(("ok    " if ok else "FAIL  ") + name + (f"  [{detail}]" if detail and not ok else ""))
        failed += 0 if ok else 1

    iscc = find_iscc(explicit_iscc)
    if iscc is None:
        print("skip  ISCC.exe not found: no local compile (CI compiles the script)")
        if require_iscc:
            return 2
    else:
        code, output = compile_iss(iscc, iss)
        print(("ok    " if code == 0 else "FAIL  ") + f"ISCC compile ({iscc}) exit {code}")
        if code != 0:
            print(output[-3000:])
            failed += 1

    print(f"\n{'FAILED' if failed else 'PASSED'}: {failed} problem(s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
