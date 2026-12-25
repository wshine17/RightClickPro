"""Install one signed RightClickPro bundle and verify the live Finder host."""
import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "RightClickPro.app"
APP = Path("/Applications/RightClickPro.app")
APP_ID = "com.local.RightClickPro"
EXT_ID = APP_ID + ".FinderSync"
EXT = Path("Contents/PlugIns/RightClickProFinderSync.appex")
MAIN_BIN = Path("Contents/MacOS/RightClickPro")
EXT_BIN = EXT / "Contents/MacOS/RightClickProFinderSync"
LSREG = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def output(*args, optional=False):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode and not optional:
        raise RuntimeError(f"{args[0]} 失败 {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout if not result.returncode else ""


def validate(bundle):
    versions = []
    for part, identifier, binary in [(bundle, APP_ID, MAIN_BIN), (bundle / EXT, EXT_ID, EXT_BIN)]:
        exe = bundle / binary
        if part.is_symlink() or exe.resolve() != exe or not os.access(exe, os.X_OK):
            raise RuntimeError(f"应用路径异常或缺少可执行文件 {exe}")
        with (part / "Contents/Info.plist").open("rb") as f:
            info = plistlib.load(f)
        if info.get("CFBundleIdentifier") != identifier or info.get("CFBundleExecutable") != exe.name:
            raise RuntimeError(f"应用标识不匹配 {part}")
        versions.append((info["CFBundleShortVersionString"], info["CFBundleVersion"]))
    if versions[0] != versions[1] or not all(versions[0]):
        raise RuntimeError("主程序与访达扩展版本不一致")
    output("codesign", "--verify", "--deep", "--strict", bundle)
    return versions[0]


def pids(name):
    result = subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", name],
                            stdout=subprocess.PIPE, text=True)
    if result.returncode not in (0, 1):
        raise RuntimeError(f"无法查询进程 {name}")
    return result.stdout.split()


def program(pid):
    return output("ps", "-p", pid, "-o", "comm=", optional=True).strip()


def finder_program():
    for pid in pids("Finder"):
        job = output("launchctl", "print", f"pid/{pid}/{EXT_ID}", optional=True)
        for line in job.splitlines():
            if line.strip().startswith("program = "):
                return line.split(" = ", 1)[1].strip()
    return ""


def running_binary(exe):
    # The same pathname can still refer to the pre-upgrade executable in memory.
    ids = pids(exe.name)
    # Finder and each Open/Save dialog can legitimately host independent copies.
    if not ids or (exe != APP / EXT_BIN and len(ids) != 1):
        return False
    expected = f"i{exe.stat().st_ino}\nn{exe}\n"
    for pid in ids:
        if program(pid) != str(exe):
            return False
        files = output("lsof", "-nP", "-a", "-p", pid, "-d", "txt", "-Fin", optional=True)
        if expected not in files:
            return False
    return True


def check_runtime():
    listing = output("pluginkit", "-m", "-v", "-i", EXT_ID, optional=True)
    active = [line.split("\t")[-1].strip() for line in listing.splitlines()
              if line.lstrip().startswith("+") and EXT_ID in line]
    if active != [str(APP / EXT)]:
        return "访达扩展未启用或注册路径不正确"
    job = finder_program()
    if job and job != str(APP / EXT_BIN):
        return f"访达仍缓存旧路径 {job}"
    for binary in (MAIN_BIN, EXT_BIN):
        if not running_binary(APP / binary):
            return f"未确认进程加载了当前文件 {APP / binary}"
    return ""


def verify_runtime(timeout=15):
    deadline = time.monotonic() + timeout
    while True:
        problem = check_runtime()
        if not problem:
            return
        if time.monotonic() >= deadline:
            raise RuntimeError(problem)
        time.sleep(0.5)


def quit_normally(identifier, name):
    original = set(pids(name))
    if not original:
        return
    # Ask AppKit to quit. Never force Finder to quit or bypass recording protection.
    output("xcrun", "swift", "-e", """
import AppKit
for app in NSRunningApplication.runningApplications(withBundleIdentifier: CommandLine.arguments[1]) {
    if !app.terminate() { exit(1) }
}
""", identifier)
    for _ in range(60):
        if not original.intersection(pids(name)):
            return
        time.sleep(0.25)
    raise RuntimeError(f"{name} 未正常退出，请先完成当前操作")


def stop_extension(recovering=False):
    output("pluginkit", "-e", "ignore", "-i", EXT_ID, optional=recovering)
    time.sleep(1)
    for pid in pids(EXT_BIN.name):
        if program(pid) in {str(APP / EXT_BIN), str(SOURCE / EXT_BIN)}:
            try:
                os.kill(int(pid), signal.SIGTERM)
            except ProcessLookupError:
                pass
    for _ in range(20):
        if not pids(EXT_BIN.name):
            return
        time.sleep(0.25)
    raise RuntimeError("旧扩展仍在运行，已中止替换")


def unregister_project_copies():
    # Leave the files in older backups intact. Only unregister this app's bundles.
    candidates = [SOURCE, ROOT / "build/prev_app.app", *(ROOT / "Backups").glob("*.app")]
    for bundle in candidates:
        if not bundle.is_dir() or bundle.is_symlink():
            continue
        try:
            with (bundle / "Contents/Info.plist").open("rb") as f:
                identifier = plistlib.load(f).get("CFBundleIdentifier")
        except (OSError, plistlib.InvalidFileException):
            continue
        if identifier == APP_ID:
            output("pluginkit", "-r", bundle / EXT, optional=True)
            output(LSREG, "-u", bundle, optional=True)


def activate():
    output(LSREG, "-f", APP)
    output("pluginkit", "-a", APP / EXT)
    output("pluginkit", "-e", "use", "-i", EXT_ID)
    output("open", "-g", APP)
    # pluginkit may report the new path while Finder's own job still uses the old one.
    for _ in range(12):
        job = finder_program()
        if job and job != str(APP / EXT_BIN):
            print("访达缓存了旧扩展路径，正在正常重启访达…", flush=True)
            quit_normally("com.apple.finder", "Finder")
            if not pids("Finder"):
                output("open", "-g", "-b", "com.apple.finder")
            break
        if job or pids(EXT_BIN.name):
            break
        time.sleep(0.25)
    verify_runtime()


def swap(staged, installed):
    # On macOS RENAME_SWAP exchanges two directory entries on the same volume.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(staged), os.fsencode(installed), 2) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


def archive_previous():
    folder = ROOT / "Backups"
    folder.mkdir(exist_ok=True)
    with tempfile.NamedTemporaryFile(prefix="RightClickPro-" + time.strftime("%Y%m%d-%H%M%S-"),
                                     suffix=".zip", dir=folder, delete=False) as f:
        path = Path(f.name)
    output("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", APP, path)
    output("unzip", "-tq", path)
    print(f"已备份原安装包 {path}", flush=True)


def replace(staged, held, upgrading):
    quit_normally(APP_ID, MAIN_BIN.name)
    switched = False
    try:
        if upgrading or pids(EXT_BIN.name):
            stop_extension()
        if upgrading:
            output("pluginkit", "-r", APP / EXT, optional=True)
        unregister_project_copies()
        SOURCE.rename(held)
        if upgrading:
            swap(staged, APP)
        else:
            staged.rename(APP)
        switched = True
        activate()
        output("diff", "-qr", held, APP)
    except BaseException:
        print("安装验证未通过，正在恢复原状态…", file=sys.stderr)
        try:
            if switched:
                quit_normally(APP_ID, MAIN_BIN.name)
                stop_extension(recovering=True)
                output("pluginkit", "-r", APP / EXT, optional=True)
                if upgrading:
                    swap(staged, APP)
                else:
                    APP.rename(staged)
        finally:
            if held.exists() and not SOURCE.exists():
                held.rename(SOURCE)
        if upgrading:
            activate()
        elif SOURCE.exists():
            output("pluginkit", "-e", "default", "-i", EXT_ID, optional=True)
        raise


def install():
    if SOURCE.is_symlink() or APP.is_symlink():
        raise RuntimeError("不允许安装到符号链接或从符号链接安装")
    if not SOURCE.exists():
        subprocess.run(["bash", ROOT / "Scripts/build.sh", "--for-install"], check=True)
    version, build = validate(SOURCE)
    upgrading = APP.exists()
    if upgrading:
        validate(APP)
    print(f"正在安装 RightClickPro {version} ({build})", flush=True)
    stage = Path(tempfile.mkdtemp(prefix=".RightClickPro-", suffix=".noindex", dir=APP.parent))
    hold = Path(tempfile.mkdtemp(prefix=".install-", suffix=".noindex", dir=ROOT / "build"))
    staged = stage / APP.name
    try:
        output("ditto", SOURCE, staged)
        validate(staged)
        output("diff", "-qr", SOURCE, staged)
        if upgrading:
            archive_previous()
    except BaseException:
        shutil.rmtree(stage)
        hold.rmdir()
        raise
    original = staged.stat().st_ino
    try:
        replace(staged, hold / "input", upgrading)
    except BaseException:
        # Never delete the previous installation if recovery itself was interrupted.
        if staged.exists() and staged.stat().st_ino == original and SOURCE.exists() and not (hold / "input").exists():
            shutil.rmtree(stage)
            hold.rmdir()
        else:
            print(f"已保留安装暂存目录 {stage} 和 {hold}", file=sys.stderr)
        raise
    shutil.rmtree(hold)
    shutil.rmtree(stage)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-only", action="store_true", help="只核对签名、注册与运行路径")
    args = parser.parse_args()
    if args.verify_only:
        validate(APP)
        verify_runtime(timeout=0)
    else:
        if os.getuid() == 0:
            raise RuntimeError("请以当前登录用户运行，勿使用 sudo")
        (ROOT / "build").mkdir(exist_ok=True)
        with (ROOT / "build/install.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            install()
    print("✅ 已核对主程序及访达扩展实际加载的文件")
    print(APP / MAIN_BIN)
    print(APP / EXT_BIN)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError, plistlib.InvalidFileException, KeyError) as error:
        sys.exit(f"❌ {error}")
