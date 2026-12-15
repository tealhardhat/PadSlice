"""Pre-download every native dependency archive with retries and resume, verifying the pinned hash.

Usage: python3.12 -I local/prefetch-deps.py build/native/deps-<platform>

CMake's ExternalProject download has no retry, and long transfers from this network get reset.
This reads the generated download-dep_*.cmake scripts for file path, hash and URLs. CMake skips
the download at build time for a file whose hash already matches.
"""
import hashlib, pathlib, re, subprocess, sys

deps = pathlib.Path(sys.argv[1])
failed = []
for script in sorted(deps.glob("*/src/*-stamp/download-*.cmake")):
    text = script.read_text()
    algo = re.search(r'file\("(\w+)" "([^"]+)" actual_value\)', text)
    expect = re.search(r'STREQUAL "([0-9a-f]{32,})"\)', text)
    urls = re.search(r"foreach\(url IN ITEMS (.*?)\)\n", text)
    if not (algo and expect and urls):
        print(f"skip {script.name}: no hash/url", flush=True)
        continue
    kind, dest = algo.group(1), pathlib.Path(algo.group(2))
    urls = re.findall(r"\[=*\[(.*?)\]=*\]", urls.group(1))

    def good():
        return dest.is_file() and hashlib.new(kind.lower(), dest.read_bytes()).hexdigest() == expect.group(1)

    if good():
        print(f"ok (cached) {dest.name}", flush=True)
        continue
    dest.parent.mkdir(parents=True, exist_ok=True)
    for url in urls:
        for attempt in range(1, 9):
            r = subprocess.run(["curl", "-fL", "--retry", "5", "--retry-all-errors", "--connect-timeout", "30",
                                "-C", "-", "-s", "-S", "-o", str(dest), url])
            if good():
                break
            if r.returncode == 0:  # complete but wrong bytes: start over
                dest.unlink(missing_ok=True)
            print(f"   retry {attempt} {dest.name} (curl {r.returncode})", flush=True)
        if good():
            break
    print(("ok " if good() else "FAILED ") + dest.name, flush=True)
    if not good():
        failed.append(dest.name)
sys.exit(1 if failed else 0)
