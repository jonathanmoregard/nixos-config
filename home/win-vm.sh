    set -euo pipefail

    IMG_DIR=/var/lib/libvirt/images
    ISO="$IMG_DIR/Win11.iso"
    DISK="$IMG_DIR/win11.qcow2"
    VM=win11
    URI=qemu:///system

    die() { echo "win-vm: $*" >&2; exit 1; }
    log() { echo "win-vm: $*" >&2; }

    usage() {
      cat >&2 <<'HELP'
Usage:
  win-vm fetch-iso <url>   download Win11 ISO to /var/lib/libvirt/images/Win11.iso
                           Get a fresh URL from:
                             https://www.microsoft.com/software-download/windows11
                           (URLs expire in ~24h — grab and use immediately.)

  win-vm create            define the win11 VM in libvirt + start install boot
                           (requires the ISO to exist)

  win-vm view              attach virt-viewer to the running VM (SPICE)
  win-vm start             start the VM (if defined + shut off)
  win-vm stop              graceful shutdown
  win-vm destroy           force-off (like pulling the plug)
  win-vm undefine          remove VM definition + disk (destructive)
  win-vm status            virsh domstate + disk sizes

Runs against qemu:///system, which asks for your password (polkit);
fetch-iso asks for it through sudo.
HELP
    }

    cmd="${1:-help}"
    shift || true

    case "$cmd" in
      fetch-iso)
        url="${1:-}"
        [ -n "$url" ] || die "missing <url>. Get one from: https://www.microsoft.com/software-download/windows11"
        # Download as jonathan (resumable), then install into the
        # root-owned image dir with sudo.
        partial="${XDG_CACHE_HOME:-$HOME/.cache}/win-vm/Win11.iso"
        mkdir -p "$(dirname "$partial")"
        log "downloading Win11 ISO to $partial (~6 GiB)…"
        # -L follow redirects; -C - resume; -o output
        if ! curl -L -C - -o "$partial" "$url"; then
          die "download failed. URL may have expired — grab a fresh one."
        fi
        size=$(stat -c '%s' "$partial")
        # sanity floor: Win11 ISO is >4 GiB; anything smaller is a broken download
        if [ "$size" -lt 4000000000 ]; then
          die "ISO is only $size bytes — download truncated or wrong URL. Remove $partial and retry."
        fi
        sudo install -D -m 0644 "$partial" "$ISO"
        rm -f "$partial"
        log "ok — $ISO ($size bytes)"
        ;;

      create)
        [ -f "$ISO" ] || die "no ISO at $ISO — run 'win-vm fetch-iso <url>' first"
        if virsh --connect "$URI" dominfo "$VM" >/dev/null 2>&1; then
          die "VM '$VM' already defined. 'win-vm undefine' first if you want to recreate."
        fi
        log "creating VM '$VM' (Q35 + UEFI + TPM 2.0, 4 vCPU, 8 GiB RAM, 60 GiB disk)…"
        virt-install \
          --connect "$URI" \
          --name "$VM" \
          --memory 8192 \
          --vcpus 4 \
          --cpu host-passthrough \
          --machine q35 \
          --boot uefi \
          --tpm backend.type=emulator,backend.version=2.0,model=tpm-crb \
          --disk "path=$DISK,size=60,format=qcow2,bus=virtio" \
          --disk "path=$ISO,device=cdrom,bus=sata" \
          --network network=default,model=virtio \
          --graphics spice \
          --video qxl \
          --sound ich9 \
          --controller type=usb,model=qemu-xhci \
          --os-variant win11 \
          --noautoconsole
        log "VM created. Attach with: win-vm view"
        ;;

      view)     exec virt-viewer --connect "$URI" "$VM" ;;
      start)    virsh --connect "$URI" start "$VM" ;;
      stop)     virsh --connect "$URI" shutdown "$VM" ;;
      destroy)  virsh --connect "$URI" destroy "$VM" ;;
      undefine)
        virsh --connect "$URI" destroy "$VM" 2>/dev/null || true
        virsh --connect "$URI" undefine "$VM" --nvram --remove-all-storage
        ;;
      status)
        virsh --connect "$URI" dominfo "$VM" 2>/dev/null || echo "not defined"
        [ -f "$DISK" ] && du -h "$DISK"
        [ -f "$ISO" ]  && du -h "$ISO"
        ;;
      -h|--help|help) usage ;;
      *) usage; die "unknown subcommand: $cmd" ;;
    esac
