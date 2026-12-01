"""Make ggml's vulkan-shaders-gen retry a failed launch and fail on a failed compile.

Upstream skips a shader whose glslc run fails (stderr output, or fork/pipe
error) and still exits 0. The build then links against a generated file
missing those shaders and fails with hundreds of "undefined reference to
matmul_*" errors that hide the cause. CI hit this on a busy 4-core runner;
`prlimit --nproc` reproduces it: exit 0, 839 of 846 mul_mm variants dropped.

Here a launch error (fork/pipe, e.g. EAGAIN under load) is retried with
backoff, and any shader that still fails ends the generator with exit 1 and
glslc's message. Each vendored copy (llama.cpp, whisper.cpp) is patched.

usage: vulkan-shaders-gen-fail-loud.py VENDOR_DIR
"""

import hashlib
import json
import pathlib
import re
import sys

RETRY = r"""\1for (int vk_attempt = 1;; ++vk_attempt) {
\1    try {
\1        stdout_str.clear();
\1        stderr_str.clear();
\1        execute_command(\2, stdout_str, stderr_str);
\1        break;
\1    } catch (const std::exception& vk_err) {
\1        if (vk_attempt >= 20) throw;
\1        std::cerr << "retrying " << name << " after: " << vk_err.what() << std::endl;
\1        std::this_thread::sleep_for(std::chrono::milliseconds(250 * vk_attempt));
\1    }
\1}"""

EDITS = [
    ("retry a failed launch",
     re.compile(r"(\n[ \t]*)execute_command\((\w+), stdout_str, stderr_str\);"),
     RETRY),
    ("fail on a shader glslc rejects",
     re.compile(r"(stderr_str << std::endl;\n[ \t]*)return;"),
     r"\1_exit(1);"),
    ("fail when retries run out",
     re.compile(r'(<< "Error executing command for " << name << ": " << e\.what\(\) << std::endl;)'),
     r"\1 _exit(1);"),
]

HEADERS = "#include <chrono>\n#include <thread>\n#include <unistd.h>\n"


def patch(path: pathlib.Path) -> str:
    text = path.read_text()
    for what, pattern, repl in EDITS:
        text, n = pattern.subn(repl, text)
        if n != 1:
            sys.exit(f"{path}: '{what}' matched {n} times, expected 1; upstream changed")
    return HEADERS + text


def main() -> None:
    vendor = pathlib.Path(sys.argv[1])
    found = sorted(vendor.glob("*/*/**/vulkan-shaders/vulkan-shaders-gen.cpp"))
    if not found:
        sys.exit(f"no vulkan-shaders-gen.cpp under {vendor}")
    for path in found:
        new = patch(path)
        path.write_text(new)
        # <vendor>/<registry>/<crate>/...: the checksum file is in <crate>.
        crate = vendor / path.relative_to(vendor).parts[0] / path.relative_to(vendor).parts[1]
        sums_path = crate / ".cargo-checksum.json"
        sums = json.loads(sums_path.read_text())
        rel = str(path.relative_to(crate))
        # nixpkgs' fetchCargoVendor writes "files": {}, so cargo checks no
        # per-file hash; update one only where a vendor tool did list it.
        if rel in sums["files"]:
            sums["files"][rel] = hashlib.sha256(new.encode()).hexdigest()
            sums_path.write_text(json.dumps(sums))
        print(f"patched {path.relative_to(vendor)}")


main()
