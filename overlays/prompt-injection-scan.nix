# `pkgs.prompt-injection-scan`: a local, offline prompt-injection classifier
# for the ~/.claude batch jobs; the RSI plugin's scan_content.py delegates to
# it when it is on PATH.
#
# Model: ProtectAI deberta-v3-base-prompt-injection-v2, the classifier
# llm-guard's PromptInjection scanner runs, from the ONNX export in its own
# repo, pinned to a Hugging Face revision so nothing downloads at runtime.
# onnxruntime + tokenizers, no torch; llm-guard itself drags in torch and
# fetches its model on first use. Tool arguments may hold credentials, so
# hosted scanners are out. Verified by checks.<system>.prompt-injection-scan.
final: prev:
let
  rev = "90c9989b1a342275dd0d1a95aad283c04e075671";
  hf = file: hash: prev.fetchurl {
    url = "https://huggingface.co/protectai/deberta-v3-base-prompt-injection-v2/resolve/${rev}/onnx/${file}";
    inherit hash;
  };
  model = prev.linkFarm "deberta-v3-base-prompt-injection-v2-onnx" [
    { name = "model.onnx"; path = hf "model.onnx" "sha256-8Op/I592Wu2958nhY6fLOKecW4hT0/dttRUhcgR7Iow="; }
    { name = "tokenizer.json"; path = hf "tokenizer.json" "sha256-dS/l8NVnitVj4b0uzB3fejun4gJNCsHboacpdeJt/y8="; }
  ];
  python = prev.python3.withPackages (ps: [ ps.numpy ps.onnxruntime ps.tokenizers ]);
in
{
  prompt-injection-scan = prev.runCommand "prompt-injection-scan" {
    nativeBuildInputs = [ prev.makeWrapper ];
    passthru = { inherit model; };
    meta.mainProgram = "prompt-injection-scan";
  } (import ../lib/script.nix ./prompt-injection-scan.sh {
    prompt_injection_scan_py = ../scripts/prompt-injection-scan.py;
    python = python;
    model = model;
  });
}
