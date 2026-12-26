# xclip exits non-zero on an empty clipboard: no targets, no image, so paste.
targets=$(timeout 2 xclip -selection clipboard -t TARGETS -o 2>/dev/null || true)

# An image wins only when the clipboard offers no text alternative (a
# screenshot is image/* alone; Chrome's "Copy image" has text/html but no
# text/plain). With both, paste the text: ctrl+v sent to a zsh pane starts
# quoted-insert, which swallows the next keystroke.
# No end anchor: `text/plain;charset=utf-8` is a text alternative too.
if printf '%s\n' "$targets" | grep -q '^image/' \
   && ! printf '%s\n' "$targets" | grep -qE '^(text/plain|UTF8_STRING|STRING|TEXT)'; then
  exec @kitty@/bin/kitty @ send-key ctrl+v
fi

exec @kitty@/bin/kitty @ action paste_from_clipboard
