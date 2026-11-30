mkdir -p $out/bin $out/lib $out/share/secret-redact
cp @secret_rules_toml@ $out/share/secret-redact/secret-rules.toml
substitute @secret_redact_py@ $out/lib/secret_redact.py \
  --subst-var-by python @python@ \
  --subst-var-by gitleaks @gitleaks@/bin/gitleaks \
  --subst-var-by rules $out/share/secret-redact/secret-rules.toml
# Precompiled and checked by hash, not mtime (the store resets mtimes): the
# hooks run this on every tool result, and compiling it each time cost ~25 ms.
@python@ -c 'import py_compile, sys; py_compile.compile(sys.argv[1], doraise=True,
  invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)' $out/lib/secret_redact.py
printf '#!%s -IS\nimport sys\nsys.path.insert(0, "%s")\nfrom secret_redact import main\nsys.exit(main(sys.argv[1:]))\n' \
  @python@ $out/lib > $out/bin/secret-redact
chmod +x $out/bin/secret-redact
