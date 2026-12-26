# Cinnamon's Tooltip.set_markup (js/ui/tooltips.js) parses tooltip text as
# Pango markup unvalidated, and that text is untrusted: window titles, and tray
# icons over D-Bus (CopyQ puts the clipboard in its tooltip, so any '&' or '<'
# breaks it). The patch validates with Pango.parse_markup and falls back to
# GLib.markup_escape_text, as js/ui/messageTray.js's _fixMarkup does.
#
# Remove it when it stops applying (upstream validates). Both attributes are
# patched: `cinnamon` and `cinnamon-common` are independent bindings onto the
# same source, and the session module reads `pkgs.cinnamon`.
final: prev:
let
  validateTooltipMarkup = pkg: pkg.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./cinnamon-tooltip-markup.patch ];
  });
in
{
  cinnamon = validateTooltipMarkup prev.cinnamon;
  cinnamon-common = validateTooltipMarkup prev.cinnamon-common;
}
