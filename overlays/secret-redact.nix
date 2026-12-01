# `pkgs.secret-redact` — the one place secrets are found and redacted for the
# Claude Code output hooks (~/.claude) and the aggregator's ingest. Both call
# this CLI instead of carrying their own copy of the gitleaks handling.
#
# stdin {"texts": [...], "timeout": s} -> stdout {"texts": [...], "counts": [{...}, ...]};
# any failure exits non-zero and the caller fails closed. The contract and its
# invariants are in scripts/secret-redact/secret_redact.py.
#
# gitleaks and the rules file are pinned to store paths at build time: no PATH
# lookup and no env var decides what scans the text.
#
# Verified by checks.<system>.secret-redact.
final: prev:
let
  python = "${prev.python3}/bin/python3";
in
{
  secret-redact = prev.runCommand "secret-redact" {
    meta.mainProgram = "secret-redact";
    passthru.gitleaks = prev.gitleaks;
  } (import ../lib/script.nix ./secret-redact.sh {
    secret_rules_toml = ../scripts/secret-redact/secret-rules.toml;
    secret_redact_py = ../scripts/secret-redact/secret_redact.py;
    python = python;
    gitleaks = prev.gitleaks;
  });
}
