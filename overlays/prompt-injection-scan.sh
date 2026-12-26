mkdir -p $out/bin $out/libexec
cp @prompt_injection_scan_py@ $out/libexec/prompt-injection-scan.py
makeWrapper @python@/bin/python3 $out/bin/prompt-injection-scan \
  --add-flags $out/libexec/prompt-injection-scan.py \
  --set PROMPT_INJECTION_MODEL_DIR @model@
