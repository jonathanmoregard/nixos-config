{ pkgs, ... }:
# No Flatpak: Discord and Android Studio come from nixpkgs. Do not enable
# services.flatpak or add flatpak runtimes.
{
  home.packages = with pkgs; [
    google-chrome
    signal-desktop
    zapzap # WhatsApp Web desktop client; there is no official Linux app
    lumo # Proton Lumo desktop (overlays/lumo.nix, repackaged official .deb)
    discord        # nixpkgs, NOT flatpak
    gimp
    calibre
    libreoffice
    qbittorrent
    keepassxc
    zoom-us
    zenity
    dropbox
    thunderbird
    obsidian # markdown vault editor for ~/Dropbox/1. Exocortex
    mpv # CLI + GUI media player; default for MP3 output from tts-tool
    vlc # GUI video player; mpv playback unreliable on long MP4 recordings
    yt-dlp # video/audio downloader CLI; nixpkgs wraps it with ffmpeg for merging
    cheese # GNOME webcam viewer/capture (see Dellan IPU6 camera notes)
    gnome-text-editor # GTK4 text editor, for scroll-behaviour comparisons
    android-studio # nixpkgs, NOT flatpak — RAM-hungry, avoid in 4GB VM
    tor-browser
    gnupg          # gpg CLI; gpg-agent is enabled via programs.gnupg.agent in modules/nixos/desktop.nix
    seahorse       # GTK key manager (PGP + SSH); discoverable via Cinnamon menu as "Passwords and Keys"
    # claude-desktop is a system package (modules/nixos/desktop.nix): a GUI app
    # shared by every user on the host.
    # Cursor IDE is `code-cursor` in nixpkgs, if it is ever wanted here.
    # OBS Studio is deliberately not installed (user decision); do not add obs-studio.
  ];

}
