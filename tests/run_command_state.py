#!/usr/bin/env python3
"""Build and test local command frameworks on Mac Catalyst. No installed shell required."""
import os
import platform
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def check_flags(build):
    # Inspect destructive commands without ever invoking them.
    expected = {
        "rm": "dflag eval fflag iflag Pflag vflag Wflag stdin_ok uid",
        "chown": "uid gid ischown gname",
        "mv": "fflg iflg nflg vflg",
        "ln": "fflag Fflag hflag iflag sflag vflag linkf linkch",
        "compress": "eval force verbose cat",
        "vfslist": "skipvfs",
        "df": "aflag hflag iflag nflag headerlen timesthrough valp",
        "w": "ep sortidle header now ws ttywidth argwidth boottime use_comma",
    }
    for name, variables in expected.items():
        target = "shell" if name == "w" else "files"
        objects = list(build.glob(f"Build/Intermediates.noindex/*/Debug-maccatalyst/{target}.build/Objects-normal*/*/{name}.o"))
        if not objects:
            raise RuntimeError(f"No compiled object for {name}")
        for obj in objects:
            output = subprocess.check_output(["xcrun", "nm", "-nm", obj], text=True)
            tls = {line.split()[-1] for line in output.splitlines() if "(__DATA,__thread_vars)" in line}
            missing = {"_" + var for var in variables.split()} - tls
            if missing:
                raise RuntimeError(f"{obj.name} missing thread-local state {sorted(missing)}")
    print("Thread-local command flags passed", flush=True)


def main(work):
    build = Path(os.getenv("IOS_COMMAND_BUILD_DIR", str(work / "build"))).resolve()
    products = build / "Build/Products/Debug-maccatalyst"
    sanitize = os.getenv("IOS_COMMAND_ASAN") == "1"
    for scheme in ("ios_system", "files", "awk", "shell", "text"):
        with (work / f"{scheme}.log").open("w+") as log:
            result = subprocess.run([
                "xcodebuild", "-project", "ios_system.xcodeproj", "-scheme", scheme,
                "-destination", "platform=macOS,variant=Mac Catalyst", "-derivedDataPath", build,
                "-enableAddressSanitizer", "YES" if sanitize else "NO",
                "CODE_SIGNING_ALLOWED=NO", "build",
            ], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
            if result.returncode:
                log.seek(0)
                print("".join(log.readlines()[-60:]))
                result.check_returncode()
    check_flags(build)
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    compiler = [
        "xcrun", "clang", "-target", f"{platform.machine()}-apple-ios18.0-macabi", "-isysroot", sdk,
        "-iframework", f"{sdk}/System/iOSSupport/System/Library/Frameworks",
        "-F", products, f"-Wl,-rpath,{products}", "-framework", "Foundation", "-framework", "ios_system",
        *(["-fsanitize=address"] if sanitize else []),
        "-fobjc-arc",
    ]
    subprocess.run([*compiler, "-dynamiclib", ROOT / "tests/startup_cancel.m",
                    "-o", work / "startup_cancel.dylib"], check=True)
    subprocess.run([*compiler, ROOT / "tests/command_state.m", "-o", work / "test"], check=True)
    subprocess.run([*compiler, "-Wl,-export_dynamic", ROOT / "tests/native_execution.m", "-o", work / "native-test"], check=True)
    if not sanitize:
        subprocess.run(["xcrun", "clang", "-target", f"{platform.machine()}-apple-ios18.0-macabi",
                        "-isysroot", sdk, "-dynamiclib", "-undefined", "dynamic_lookup",
                        ROOT / "tests/line_allocation_fault.c", "-o", work / "line-fault.dylib"], check=True)
    (work / "commandDictionary.plist").write_bytes((ROOT / "Resources/commandDictionary.plist").read_bytes())
    # Keep the process cwd, test files and temporary sort data in this new directory.
    for executable in ("test", "native-test"):
        environment = dict(os.environ, DYLD_FRAMEWORK_PATH=str(products), TMPDIR=str(work))
        if executable == "native-test" and not sanitize:
            environment.update(DYLD_INSERT_LIBRARIES=str(work / "line-fault.dylib"), IOS_LINE_ALLOCATION_FAULTS="1")
        result = subprocess.run([work / executable, work], cwd=work, stderr=subprocess.PIPE,
                                env=environment)
        if result.returncode or b"segmentation fault" in result.stderr or b"bus error" in result.stderr:
            print(result.stderr.decode(errors="replace")[-8000:])
            raise SystemExit(1)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="ios-command-state-") as directory:
        main(Path(directory).resolve())
