    set -euo pipefail

    fail() {
      echo "FAIL: $*"
      for f in *.log; do
        [ -f "$f" ] && { echo "=== $f ==="; cat "$f"; }
      done
      exit 1
    }

    [ "$deployedBin" = "$tool" ] || \
      fail "deployed add-secret ($deployedBin) != tested tool ($tool)"

    export HOME="$PWD/home"
    mkdir -p "$HOME"
    git config --global user.email "harness@example.invalid"
    git config --global user.name  "harness"
    git config --global init.defaultBranch main

    # Layouts: profile (default; the dellan shape, where the host file has no
    # marker and profiles/workstation/default.nix holds it), host
    # (hosts/example-server/default.nix has its own marker), nomarker (none).
    mkfixture() {
      local root="$1" layout="${2:-profile}"
      mkdir -p "$root/hosts/dellan" "$root/hosts/example-server" \
        "$root/profiles/workstation" "$root/secrets" "$root/modules/nixos"

      # Presence only: in TEST_MODE add-secret checks that flake.nix exists.
      : > "$root/flake.nix"

      # Real shape, throwaway key: add-secret reads the master pubkeys from here.
      cat > "$root/modules/nixos/agenix-rekey-common.nix" <<'NIXFILE'
{ ... }:
{
  age.rekey = {
    masterIdentities = [
      {
        identity = "/home/jonathan/.ssh/id_ed25519";
        pubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan";
      }
      {
        identity = "/home/jonathan/.ssh/id_ed25519";
        pubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo";
      }
    ];
  };
}
NIXFILE

      # Marker-free host files; the layout below adds the declaration file.
      cat > "$root/hosts/dellan/default.nix" <<'NIXFILE'
{ ... }:
{
  imports = [ ../../profiles/workstation ];
  networking.hostName = "dellan";
}
NIXFILE
      cat > "$root/hosts/example-server/default.nix" <<'NIXFILE'
{ ... }:
{
  networking.hostName = "example-server";
}
NIXFILE

      # The declaration file holds an existing secret and, unless nomarker,
      # the insertion marker.
      case "$layout" in
        profile|nomarker) decl="$root/profiles/workstation/default.nix" ;;
        host)             decl="$root/hosts/example-server/default.nix" ;;
        *)                fail "unknown fixture layout: $layout" ;;
      esac
      cat > "$decl" <<'NIXFILE'
{ config, ... }:
{
  age.secrets.pre-existing = {
    rekeyFile = ../../secrets/pre-existing.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  # add-secret:insert-here
}
NIXFILE
      if [ "$layout" = nomarker ]; then
        grep -v "add-secret:insert-here" "$decl" > "$decl.tmp"
        mv "$decl.tmp" "$decl"
      fi

      ( cd "$root" && git init -q && git add -A && git commit -qm init )
    }

    # --- 1. name validation --------------------------------------------
    mkfixture "$PWD/f-badname"
    ( cd "$PWD/f-badname" && ADD_SECRET_TEST_MODE=1 "$tool" BadName --from-stdin ) \
      </dev/null >bad-uppercase.log 2>&1 && fail "accepted uppercase name" || true
    grep -q "invalid name" bad-uppercase.log \
      || fail "no invalid-name error for 'BadName'"

    ( cd "$PWD/f-badname" && ADD_SECRET_TEST_MODE=1 "$tool" 1leading --from-stdin ) \
      </dev/null >bad-leading-digit.log 2>&1 && fail "accepted leading-digit name" || true
    grep -q "invalid name" bad-leading-digit.log \
      || fail "no invalid-name error for '1leading'"

    # --- 2. preflight refuses outside a worktree root -------------------
    mkdir -p "$PWD/notarepo"
    ( cd "$PWD/notarepo" && ADD_SECRET_TEST_MODE=1 "$tool" foo --from-stdin ) \
      </dev/null >notarepo.log 2>&1 && fail "accepted non-worktree cwd" || true
    grep -q "not a nixos-config worktree root" notarepo.log \
      || fail "no preflight error message"

    # --- 3. refuse when secret already declared -------------------------
    mkfixture "$PWD/f-dup"
    ( cd "$PWD/f-dup" && ADD_SECRET_TEST_MODE=1 "$tool" pre-existing --from-stdin ) \
      </dev/null >dup.log 2>&1 && fail "accepted duplicate declaration" || true
    grep -q "already declared" dup.log \
      || fail "no already-declared error"

    # --- 4. happy path (TEST_MODE=1) ------------------------------------
    mkfixture "$PWD/f-ok"
    ( cd "$PWD/f-ok" && \
        printf 'sk_test_hunter2\n' | ADD_SECRET_TEST_MODE=1 "$tool" my-new-key --from-stdin ) \
      >ok.log 2>&1 || fail "happy path failed"

    # 4a. a valid age v1 file: the header is 'age-encryption.org/v1\n', 22 bytes
    ageFile="$PWD/f-ok/secrets/my-new-key.age"
    [ -f "$ageFile" ] || fail "secrets/my-new-key.age was not created"
    head -c 22 "$ageFile" | grep -qF "age-encryption.org/v1" \
      || { echo "--- first 64 bytes of $ageFile ---"; head -c 64 "$ageFile" | od -c | head -4; fail ".age file lacks the age v1 header"; }
    # 4a'. encrypted to every master identity, or the other workstation cannot
    # rekey or edit the secret.
    stanzas=$(grep -ac '^-> ssh-ed25519 ' "$ageFile" || true)
    [ "$stanzas" = 2 ] || fail "expected 2 ssh-ed25519 recipient stanzas (one per master identity), got $stanzas"

    declFile="$PWD/f-ok/profiles/workstation/default.nix"
    grep -q "age.secrets.my-new-key = {"          "$declFile" || fail "profile missing 'age.secrets.my-new-key = {'"
    grep -q "rekeyFile = ../../secrets/my-new-key.age;" "$declFile" || fail "profile missing rekeyFile line"
    grep -q "owner = \"jonathan\";"               "$declFile" || fail "profile missing owner line"
    grep -q "group = \"users\";"                  "$declFile" || fail "profile missing group line"
    grep -q "mode = \"0400\";"                    "$declFile" || fail "profile missing mode line"
    ! grep -q "my-new-key" "$PWD/f-ok/hosts/dellan/default.nix" \
      || fail "declaration leaked into the marker-free host file"

    grep -q "# add-secret:insert-here" "$declFile" || fail "insertion marker was consumed"

    block_line=$(grep -n "age.secrets.my-new-key = {" "$declFile" | cut -d: -f1)
    marker_line=$(grep -n "# add-secret:insert-here" "$declFile" | cut -d: -f1)
    [ "$block_line" -lt "$marker_line" ] \
      || fail "new block ($block_line) was inserted below marker ($marker_line)"

    # --- 5. custom owner/group/mode flow through ------------------------
    mkfixture "$PWD/f-custom"
    ( cd "$PWD/f-custom" && \
        printf 'val\n' | ADD_SECRET_TEST_MODE=1 "$tool" custom-secret \
          --from-stdin --owner root --group wheel --mode 0440 ) \
      >custom.log 2>&1 || fail "custom flags path failed"
    grep -q "owner = \"root\";"  "$PWD/f-custom/profiles/workstation/default.nix" || fail "custom owner not applied"
    grep -q "group = \"wheel\";" "$PWD/f-custom/profiles/workstation/default.nix" || fail "custom group not applied"
    grep -q "mode = \"0440\";"   "$PWD/f-custom/profiles/workstation/default.nix" || fail "custom mode not applied"

    # --- 6. an existing .age file without a declaration must refuse -----
    mkfixture "$PWD/f-exists"
    printf 'x' | age -r "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan" \
      -o "$PWD/f-exists/secrets/orphan.age"
    ( cd "$PWD/f-exists" && printf 'v\n' | ADD_SECRET_TEST_MODE=1 "$tool" orphan --from-stdin ) \
      >exists.log 2>&1 && fail "accepted overwrite of pre-existing .age file" || true
    grep -q "already exists on disk" exists.log \
      || fail "no already-exists-on-disk error"

    # --- 7. KEY=VALUE sanitisation strips the prefix --------------------
    mkfixture "$PWD/f-strip"
    ( cd "$PWD/f-strip" && \
        printf 'FOO_API_KEY=abc123xyz\n' | ADD_SECRET_TEST_MODE=1 "$tool" stripme --from-stdin ) \
      >strip.log 2>&1 || fail "sanitise path failed"
    grep -q "stripping to just the value" strip.log \
      || fail "no strip log line — sanitiser did not fire on KEY=VALUE"
    # The value cannot be decrypted without the master identity, so only check
    # that the ciphertext is non-empty.
    [ -s "$PWD/f-strip/secrets/stripme.age" ] || fail "stripme.age is empty"

    # --- 8. no source flag + piped stdin → read stdin ------------------
    # The nix sandbox has no controlling tty, so this covers only the stdin
    # branch of auto-detect, not the prompt branch.
    mkfixture "$PWD/f-auto-stdin"
    ( cd "$PWD/f-auto-stdin" && \
        printf 'piped-value\n' | ADD_SECRET_TEST_MODE=1 "$tool" auto-stdin ) \
      >auto-stdin.log 2>&1 || fail "auto-detect stdin path failed"
    grep -q "reading value from stdin (piped)" auto-stdin.log \
      || fail "no auto-detect log line — stdin auto-detect did not fire"
    [ -f "$PWD/f-auto-stdin/secrets/auto-stdin.age" ] \
      || fail "auto-detect stdin path did not write the .age file"

    # --- 9. no source flag + stdin from /dev/null → must refuse --------
    # /dev/null is not a tty, so auto-detect picks stdin and the empty-value
    # guard refuses: an empty stdin must never be encrypted as the secret.
    mkfixture "$PWD/f-auto-empty"
    ( cd "$PWD/f-auto-empty" && ADD_SECRET_TEST_MODE=1 "$tool" auto-empty </dev/null ) \
      >auto-empty.log 2>&1 && fail "auto-detect accepted empty piped value" || true
    grep -q "empty" auto-empty.log \
      || fail "no empty-value refusal on auto-detect + /dev/null"
    [ ! -f "$PWD/f-auto-empty/secrets/auto-empty.age" ] \
      || fail "auto-empty .age file was created despite empty input"

    # --- 10. explicit --prompt with piped stdin must refuse (no tty), not
    # read stdin.
    mkfixture "$PWD/f-explicit-prompt"
    ( cd "$PWD/f-explicit-prompt" && \
        printf 'ignored-piped-value\n' | ADD_SECRET_TEST_MODE=1 "$tool" explicit-prompt --prompt ) \
      >explicit-prompt.log 2>&1 && fail "--prompt silently read piped stdin (override was ignored)" || true
    grep -q "controlling tty" explicit-prompt.log \
      || fail "no tty-required error when --prompt used non-interactively"
    [ ! -f "$PWD/f-explicit-prompt/secrets/explicit-prompt.age" ] \
      || fail "--prompt override was ignored — .age file created from piped stdin"

    # --- 10b. prompts stay visible on the controlling tty ---------------
    # `script` supplies a real PTY. A bare `exec 3</dev/tty 2>/dev/null` in
    # read_value's subshell would swallow both prompts.
    mkfixture "$PWD/f-prompt-tty"
    # Absolute path taken before the subshell's `cd`: the redirect below is
    # expanded after it, when $PWD is already the fixture.
    prompt_input="$PWD/prompt-input"
    printf 'prompt-value\nprompt-value\n' >"$prompt_input"
    ( cd "$PWD/f-prompt-tty" && \
        timeout 5 script -qec \
          "ADD_SECRET_TEST_MODE=1 '$tool' prompt-tty --prompt" \
          /dev/null <"$prompt_input" ) \
      >prompt-tty.log 2>&1 || fail "prompt mode hung or failed under a controlling tty"
    grep -q "value for prompt-tty:" prompt-tty.log \
      || fail "prompt mode did not display its first prompt"
    grep -q "confirm" prompt-tty.log \
      || fail "prompt mode did not display its confirmation prompt"
    [ -f "$PWD/f-prompt-tty/secrets/prompt-tty.age" ] \
      || fail "prompt mode did not write the .age file"

    # --- 11. --host example-server writes into that host file, never into
    # the workstation profile.
    mkfixture "$PWD/f-host" host
    ( cd "$PWD/f-host" && \
        printf 'v\n' | ADD_SECRET_TEST_MODE=1 "$tool" server-key --from-stdin --host example-server ) \
      >host.log 2>&1 || fail "host-marker path failed"
    grep -q "age.secrets.server-key = {" "$PWD/f-host/hosts/example-server/default.nix" \
      || fail "host-marker path did not declare in hosts/example-server/default.nix"
    [ ! -s "$PWD/f-host/profiles/workstation/default.nix" ] \
      || fail "host-marker path wrote into the workstation profile"
    ( cd "$PWD/f-host" && ADD_SECRET_TEST_MODE=1 "$tool" pre-existing --from-stdin --host example-server ) \
      </dev/null >host-dup.log 2>&1 && fail "accepted duplicate host-file declaration" || true
    grep -q "already declared in hosts/example-server/default.nix" host-dup.log \
      || fail "no already-declared error naming the host file"

    # --- 12. no marker anywhere: refuse and leave no .age behind --------
    mkfixture "$PWD/f-nomarker" nomarker
    ( cd "$PWD/f-nomarker" && printf 'v\n' | ADD_SECRET_TEST_MODE=1 "$tool" lost --from-stdin ) \
      >nomarker.log 2>&1 && fail "accepted insertion without a marker" || true
    grep -q "not found in profiles/workstation/default.nix" nomarker.log \
      || fail "no missing-marker error naming the profile"
    [ ! -f "$PWD/f-nomarker/secrets/lost.age" ] \
      || fail "missing-marker refusal left secrets/lost.age behind"

    # --- 13. --from-clipboard on X11 (no Wayland) ------------------------
    # A real Xvfb with xclip as clipboard owner. The fixture's first master
    # pubkey is swapped for a key generated here, so the stored value can be
    # decrypted and compared.
    mkdir -p "$PWD/xdg"
    Xvfb :99 -nolisten tcp -nolisten unix >xvfb.log 2>&1 &
    xvfb_pid=$!
    # xclip -i forks and stays the selection owner; retry until Xvfb
    # accepts connections.
    for _ in $(seq 100); do
      printf 'clip-x11-value' | DISPLAY=:99 xclip -selection clipboard -i 2>/dev/null && break
      sleep 0.1
    done
    [ "$(DISPLAY=:99 xclip -selection clipboard -o 2>/dev/null)" = clip-x11-value ] \
      || fail "could not seed the X11 clipboard (see xvfb.log)"

    ssh-keygen -q -t ed25519 -N "" -C harness -f "$PWD/clipkey"
    mkclipfixture() {
      mkfixture "$1"
      sed -i "0,/pubkey = \"[^\"]*\"/s||pubkey = \"$(cat "$PWD/clipkey.pub")\"|" \
        "$1/modules/nixos/agenix-rekey-common.nix"
    }

    mkclipfixture "$PWD/f-clip-x11"
    ( cd "$PWD/f-clip-x11" && env -u WAYLAND_DISPLAY DISPLAY=:99 \
        ADD_SECRET_TEST_MODE=1 "$tool" clip-x11 --from-clipboard ) \
      </dev/null >clip-x11.log 2>&1 || fail "X11 clipboard path failed"
    got=$(age -d -i "$PWD/clipkey" "$PWD/f-clip-x11/secrets/clip-x11.age") \
      || fail "could not decrypt clip-x11.age"
    [ "$got" = "clip-x11-value" ] || fail "X11 clipboard stored '$got', expected 'clip-x11-value'"

    # --- 14. WAYLAND_DISPLAY set but unusable → falls back to X11 --------
    mkclipfixture "$PWD/f-clip-fallback"
    ( cd "$PWD/f-clip-fallback" && \
        env WAYLAND_DISPLAY=wayland-absent XDG_RUNTIME_DIR="$PWD/xdg" DISPLAY=:99 \
        ADD_SECRET_TEST_MODE=1 "$tool" clip-fallback --from-clipboard ) \
      </dev/null >clip-fallback.log 2>&1 || fail "dead-Wayland fallback to X11 failed"
    got=$(age -d -i "$PWD/clipkey" "$PWD/f-clip-fallback/secrets/clip-fallback.age") \
      || fail "could not decrypt clip-fallback.age"
    [ "$got" = "clip-x11-value" ] || fail "fallback stored '$got', expected 'clip-x11-value'"

    kill "$xvfb_pid" 2>/dev/null || true

    # --- 15. no graphical session → clear refusal, no .age --------------
    mkfixture "$PWD/f-clip-none"
    ( cd "$PWD/f-clip-none" && env -u WAYLAND_DISPLAY -u DISPLAY \
        ADD_SECRET_TEST_MODE=1 "$tool" clip-none --from-clipboard ) \
      </dev/null >clip-none.log 2>&1 && fail "accepted --from-clipboard without a session" || true
    grep -q "needs a graphical session" clip-none.log \
      || fail "no clear error when neither WAYLAND_DISPLAY nor DISPLAY is set"
    [ ! -f "$PWD/f-clip-none/secrets/clip-none.age" ] \
      || fail "clipboard refusal left secrets/clip-none.age behind"

    echo "ok: name-validate, preflight, dup-refuse, happy-path, custom-attrs, exists-refuse, KEY= strip, auto-detect-stdin, auto-detect-empty-refuse, explicit-prompt-override, prompt-tty, host-marker, no-marker-refuse, clipboard-x11, clipboard-wayland-fallback, clipboard-no-session"
    touch "$out"
