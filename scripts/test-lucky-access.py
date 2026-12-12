"""Run only against private fixtures. Optional --core tests an offline Linux build."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--core", type=Path, help="Local test binary, copied into an isolated directory")
opt = parser.parse_args()


def executable(path, text):
    path.write_text(text)
    path.chmod(0o700)
    return path


with tempfile.TemporaryDirectory(prefix="luci-lucky-access-") as name:
    root = Path(name)
    fixture = root / "config"
    fixture.mkdir(mode=0o700)
    base, admin = fixture / "lucky_base.lkcf", fixture / "admin.toml"
    binary, init = root / "lucky", root / "init"
    helper = (repo / "lucky/files/lucky-call").read_text()
    # A root-owned router is represented by the unprivileged test user.
    helper = (helper.replace("PROG=/usr/bin/lucky", f"PROG={binary}")
              .replace("INIT=/etc/init.d/lucky", f"INIT={init}")
              .replace("RESET_LOCK_DIR=/var/lock/lucky-reset-auth.lock", f"RESET_LOCK_DIR={root}/reset-lock")
              .replace(" = 1:0 ]", f" = 1:{os.getuid()} ]"))
    call = executable(root / "call", helper)
    # Exercise the real init preflight without procd, UCI or any listener.
    startup = (repo / "lucky/files/lucky.init").read_text().split("start_service() {", 1)[0]
    startup = startup.replace("#!/bin/sh /etc/rc.common", "#!/bin/sh").replace("PROG=/usr/bin/lucky", f"PROG={binary}")
    start = executable(root / "preflight", startup + r"""
config_get_bool() { enabled=1; logger_enabled=0; }
config_get() { config_dir="$FIXTURE"; }
logger() { :; }
procd_open_instance() { echo "accepted"; }
procd_set_param() { :; }
procd_close_instance() { :; }
start_instance test
""")
    executable(root / "uci", '#!/bin/sh\nprintf "%s\\n" "$FIXTURE"\n')
    executable(init, '#!/bin/sh\nprintf "%s\\n" "$1" >> actions\n')
    executable(root / "jsonfilter", """#!/usr/bin/env python3
import json, sys
print(str(json.load(sys.stdin)["passwordLogin"]).lower())
""")
    env = dict(os.environ, PATH=f"{root}:/usr/bin:/bin", HOME=str(root), TMPDIR=str(root), FIXTURE=str(fixture))

    def run(*args, success=True, **kw):
        result = subprocess.run(args, env={**env, **kw}, cwd=root, timeout=40, capture_output=True)
        assert (result.returncode == 0) is success, (Path(args[0]).name, result.returncode)
        return result.stdout + result.stderr if "-help" in args else result.stdout

    def put(path, data):
        path.write_text(data)
        path.chmod(0o600)

    def reset():
        result = json.loads(run(call, "reset-auth"))
        assert result["account"] == "admin" and re.fullmatch("[0-9a-f]{24}", result["password"])
        assert result["restarted"]
        return result

    # Do not record credentials even in the test log. Mark only the command.
    executable(binary, """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
if "-help" in args:
    print("-setconf")
    print("-baseConfInfo")
    if os.environ.get("MODERN") or (not os.environ.get("OLD") and (Path(os.environ["FIXTURE"])/"admin.toml").exists()): print("-adminCheck")
    sys.exit(2 if os.environ.get("FAIL_HELP") else 0)
directory = Path(args[args.index("-cd")+1])
if "-adminCheck" in args:
    print(json.dumps({"valid": True, "passwordLogin": (directory/"admin.toml").read_text()=="on"}))
    sys.exit(0)
key = args[args.index("-key")+1]
with open("keys", "a") as f:
    print(key, file=f)
if os.environ.get("FAIL") == key: sys.exit(4)
if key == "ResetAdminLocal":
    assert "-value" not in args and len(sys.stdin.readline().strip())==24
    (directory/"admin.toml").write_text("off")
elif key == "PasswordLogin":
    assert args[args.index("-value")+1]=="true"
    (directory/"admin.toml").write_text("on")
else:
    assert directory != Path(os.environ["FIXTURE"])
    with (directory/"lucky_base.lkcf").open("a") as f: print(key,file=f)
""")
    put(base, "initial\n")
    put(admin, "off")
    run(call, "reset-auth", success=False, OLD="1")
    assert reset()["passwordLogin"] is False
    run(call, "reset-auth", success=False, FAIL="ResetAdminLocal")
    assert (root/"keys").read_text().splitlines() == ["ResetAdminLocal"]*2
    run(call, "enable-password")
    assert admin.read_text() == "on"
    admin.unlink()
    for name in ("admin.toml.example", ".admin.example.owner", ".admin.boot", ".admin.before-migration", ".admin-security.state"):
        marker = fixture / name
        put(marker, "local draft")
        run(start, success=False, OLD="1")
        run(start, success=False, MODERN="1", FAIL_HELP="1")
        assert run(start, MODERN="1").strip() == b"accepted"
        run(call, "reset-auth", success=False, OLD="1")
        run(call, "reset-auth", success=False, MODERN="1")
        assert marker.read_text() == "local draft" and not admin.exists() and base.read_text() == "initial\n"
        marker.unlink()
    run(call, "reset-auth", success=False, FAIL_HELP="1")
    assert base.read_text() == "initial\n" and not admin.exists()
    run(call, "reset-auth", MODERN="1")
    assert admin.read_text() == "off"
    admin.unlink()
    for key in ("AllowInternetaccess", "AdminAccount", "AdminPassword"):
        run(call, "reset-auth", success=False, FAIL=key)
        assert base.read_text() == "initial\n" and not list(fixture.glob(".lucky-reset.*"))
    assert reset()["passwordLogin"] is None
    assert base.read_text().splitlines() == ["initial", "AllowInternetaccess", "AdminAccount", "AdminPassword"]
    assert base.stat().st_mode & 0o777 == 0o600
    admin.symlink_to(base)
    run(call, "reset-auth", success=False)
    admin.unlink()
    os.link(base, admin)
    run(call, "reset-auth", success=False)
    admin.unlink()
    base.unlink()
    print("PASS: stdin reset, separate enable, legacy isolation, failure rollback and link refusal")

    if opt.core:
        binary.unlink()
        shutil.copyfile(opt.core.resolve(), binary)
        binary.chmod(0o700)
        run(binary, "-cd", fixture, "-setconf", "-key", "AdminWebListenPort", "-value", "18627")
        assert base.is_file() and admin.is_file()
        run(binary, "-cd", fixture, "-setconf", "-key", "AllowInternetaccess", "-value", "true")
        run(binary, "-cd", fixture, "-setconf", "-key", "PasswordLogin", "-value", "false")
        assert reset()["passwordLogin"] is False
        assert admin.stat().st_mode & 0o777 == 0o600
        info = json.loads(run(binary, "-cd", fixture, "-baseConfInfo"))["BaseConfigure"]
        assert info["AdminWebListenPort"] == 18627 and info["AllowInternetaccess"] is False
        assert set(info) == {"AdminWebListenPort", "SafeURL", "AllowInternetaccess"}
        run(call, "enable-password")
        assert json.loads(run(binary, "-adminCheck", "-cd", fixture))["passwordLogin"] is True
        if b"-rebuildAdminFile" in run(binary, "-help"):
            other = root / "other"
            other.mkdir(mode=0o700)
            run(binary, "-cd", other, "-setconf", "-key", "AdminWebListenPort", "-value", "18628")
            assert json.loads(run(binary, "-adminCheck", "-cd", other))["valid"]
            shutil.copyfile(admin, other / "admin.toml")
            run(binary, "-adminCheck", "-cd", other, success=False)
            run(binary, "-baseConfInfo", "-cd", other, success=False)
            run(binary, "-adminBackupBase", root / "cross-export", "-cd", other, success=False)
            assert not (root / "cross-export").exists()
            print("PASS: a different instance cannot load or export this administrator file")
        print("PASS: actual offline core reset, access policy and redacted base query")
        subprocess.run([shutil.which("lua5.1") or "lua5.1", str(repo/"scripts/test-lucky-access.lua"), str(root), str(repo)],
                       env=env, cwd=root, timeout=80, check=True)
