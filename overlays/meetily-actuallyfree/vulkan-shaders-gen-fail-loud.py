"""Make ggml's vulkan-shaders-gen retry a failed launch and fail on a failed compile.

Upstream skips a shader whose glslc run fails (stderr output, or fork/pipe
error) and still exits 0. The build then links against a generated file
missing those shaders and fails with hundreds of "undefined reference to
matmul_*" errors that hide the cause. CI hit this on a busy 4-core runner;
`prlimit --nproc` reproduces it: exit 0, 839 of 846 mul_mm variants dropped.

Here glslc is started with vfork (no copy of the generator's memory, which
CI's fork refused with ENOMEM), a launch error is retried with backoff, and
any shader that still fails (stderr output, or a glslc that exits nonzero or
is killed, which upstream did not check) ends the generator with exit 1,
glslc's message and its status. Each vendored copy (llama.cpp, whisper.cpp)
is patched.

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
    # Upstream discards glslc's exit status: a glslc killed by a signal (the
    # OOM killer) writes nothing to stderr, so its shader counted as compiled.
    # A nonzero status now goes to stderr_str, which fails the shader above.
    ("fail on a glslc that exits nonzero (POSIX)",
     re.compile(r"([ \t]*)waitpid\(pid, nullptr, 0\);"),
     r"""\1int vk_status = 0;
\1if (waitpid(pid, &vk_status, 0) < 0) {
\1    stderr_str += "\\nwaitpid failed: " + std::string(strerror(errno));
\1} else if (WIFSIGNALED(vk_status)) {
\1    stderr_str += "\\nglslc killed by signal " + std::to_string(WTERMSIG(vk_status));
\1} else if (WEXITSTATUS(vk_status) != 0) {
\1    stderr_str += "\\nglslc exited with status " + std::to_string(WEXITSTATUS(vk_status));
\1}"""),
    ("fail on a glslc that exits nonzero (Windows)",
     re.compile(r"([ \t]*)WaitForSingleObject\(pi\.hProcess, INFINITE\);"),
     r"""\1WaitForSingleObject(pi.hProcess, INFINITE);
\1DWORD vk_code = 0;
\1if (!GetExitCodeProcess(pi.hProcess, &vk_code) || vk_code != 0) {
\1    stderr_str += "\\nglslc exited with status " + std::to_string(vk_code);
\1}"""),
]

HEADERS = "#include <chrono>\n#include <thread>\n#include <unistd.h>\n"

# fork() copies the generator's address space for each glslc run; under
# memory pressure the kernel refuses with ENOMEM ("Cannot allocate memory",
# PR CI after the retry above), every attempt. vfork() shares it until exec,
# as posix_spawn does. The child may then only call close/dup2/exec/_exit, so
# llama.cpp's argv, built after the fork, moves before it.
FORK = re.compile(r"pid_t pid = fork\(\);")
ARGV_AFTER_FORK = re.compile(
    r"(\n[ \t]*pid_t pid = vfork\(\);\n[ \t]*if \(pid < 0\) \{\n(?:[^\n]*\n){1,3}?[ \t]*\}\n)"
    r"\n([ \t]*std::vector<char\*> argv;\n[ \t]*for \(std::string& part : command\) \{\n"
    r"[ \t]*argv\.push_back\(part\.data\(\)\);\n[ \t]*\}\n[ \t]*argv\.push_back\(nullptr\);\n)"
)
CHILD = re.compile(r"vfork\(\);(.*?)if \(pid == 0\) \{(.*?)_exit\(EXIT_FAILURE\);", re.DOTALL)


def use_vfork(path: pathlib.Path, text: str) -> str:
    text, n = FORK.subn("pid_t pid = vfork();", text)
    if n != 1:
        sys.exit(f"{path}: 'start glslc with vfork' matched {n} times, expected 1; upstream changed")
    text, _ = ARGV_AFTER_FORK.subn(lambda m: "\n" + m.group(2) + m.group(1), text)
    child = CHILD.search(text)
    if not child:
        sys.exit(f"{path}: no vfork child block found; upstream changed")
    between = child.group(1) + child.group(2)
    if re.search(r"push_back|std::string|new |malloc", between):
        sys.exit(f"{path}: the vfork child allocates before exec; upstream changed")
    return text


# Upstream throws without closing its pipes, so each failed launch the retry
# loop absorbs would leak up to four descriptors until the table is full.
CLOSE_ALL = "close(stdout_pipe[0]); close(stdout_pipe[1]); close(stderr_pipe[0]); close(stderr_pipe[1]);"
PIPE_EDITS = [
    ("close the first pipe when the second fails",
     re.compile(r"([ \t]*)if \(pipe\(stdout_pipe\) != 0 \|\| pipe\(stderr_pipe\) != 0\) \{\n"
                r"[ \t]*throw std::runtime_error\(\"Failed to create pipes\"\);\n[ \t]*\}"),
     lambda m: (f'{m[1]}if (pipe(stdout_pipe) != 0) {{\n'
                f'{m[1]}    throw std::runtime_error("Failed to create pipes");\n'
                f'{m[1]}}}\n'
                f'{m[1]}if (pipe(stderr_pipe) != 0) {{\n'
                f'{m[1]}    close(stdout_pipe[0]); close(stdout_pipe[1]);\n'
                f'{m[1]}    throw std::runtime_error("Failed to create pipes");\n'
                f'{m[1]}}}')),
    ("close the pipes when vfork fails",
     re.compile(r"(pid_t pid = vfork\(\);\n[ \t]*if \(pid < 0\) \{\n(?:[ \t]*std::cerr[^\n]*\n)?)([ \t]*)throw"),
     lambda m: f"{m[1]}{m[2]}{CLOSE_ALL}\n{m[2]}throw"),
]


def patch(path: pathlib.Path) -> str:
    text = path.read_text()
    for what, pattern, repl in EDITS:
        text, n = pattern.subn(repl, text)
        if n != 1:
            sys.exit(f"{path}: '{what}' matched {n} times, expected 1; upstream changed")
    text = use_vfork(path, text)
    for what, pattern, repl in PIPE_EDITS:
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
