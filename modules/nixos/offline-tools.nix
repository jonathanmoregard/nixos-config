# Small tools for an outage, next to offline-ai: navigate, compute exactly, look
# a word up, read scanned paper, listen to radio with an SDR dongle. Only dictd
# runs a daemon (TCP 2628, closed by the firewall).
#
# Needs doing while online: the Sweden region in Organic Maps, and docsets in
# Zeal (Tools > Docsets).
{ pkgs, ... }:
{
  environment.systemPackages = with pkgs; [
    organicmaps # offline OSM maps, search and routing (`OMaps`)
    kiwix # desktop reader for the survival-corpus ZIMs without the model
    zeal # offline API docs (docsets downloaded in-app)
    qalculate-gtk # exact unit-aware arithmetic
    libqalculate # `qalc` on the CLI
    tesseract # OCR, all languages incl. swe
    man-pages
    man-pages-posix
    rtl-sdr # rtl_fm: tune FM (Sveriges Radio P4) with a ~30 EUR dongle
    multimon-ng # decode POCSAG/APRS/EAS/Morse from rtl_fm audio
    direwolf # APRS software TNC
  ];

  # Lets jonathan use an RTL-SDR dongle without root (plugdev + udev rules,
  # DVB driver blacklisted so it does not grab the stick).
  hardware.rtl-sdr.enable = true;
  users.users.jonathan.extraGroups = [ "plugdev" ];

  # `dict <word>`: English definitions (WordNet, Wiktionary). No Swedish
  # dictd database exists in nixpkgs; the model covers sv<->en.
  services.dictd = {
    enable = true;
    DBs = with pkgs.dictdDBs; [ wordnet wiktionary ];
  };

  # tldr pages, refreshed by home-manager's tldr-update timer while online
  # so the cache is there when the network is not.
  home-manager.users.jonathan.programs.tealdeer.enable = true;
}
