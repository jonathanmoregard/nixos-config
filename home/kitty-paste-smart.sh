# `|| true` because xclip exits non-zero on an empty clipboard, which
# is not an error here: no targets means no image, means paste.
targets=$(timeout 2 xclip -selection clipboard -t TARGETS -o 2>/dev/null || true)

# An image wins only when the clipboard offers no text alternative.
# A screenshot carries image/* alone, so the case this exists for is
# covered; so is Chrome's "Copy image", which offers image/png and
# text/html but no text/plain and therefore still counts as an image.
# A clipboard genuinely offering both (measured with CopyQ: image/png
# AND text/plain at once) pastes the text.
#
# The tie-break costs something either way, so neither side gets
# called free: text-first loses the image in a claude pane, and
# image-first sends a real ctrl+v to zsh in a shell pane, where
# quoted-insert then takes the NEXT keystroke literally (a following
# ctrl+c inserts a literal ^C instead of interrupting). Text-first
# because a clipboard offering both is rare while a shell pane is
# where most ctrl+v presses land. Deciding per pane is possible --
# `kitty @ ls --match state:focused` over this same fd channel reports
# foreground_processes -- and is deliberately not done for one rare
# case. That quoted-insert cost is unavoidable for the image-ONLY
# case, which is the case this binding exists for; previously the key
# was swallowed there instead, and the shell's own binding is not
# kitty's to suppress.
#
# The text alternatives are matched with no end anchor on purpose:
# `text/plain;charset=utf-8` is a text alternative too.
if printf '%s\n' "$targets" | grep -q '^image/' \
   && ! printf '%s\n' "$targets" | grep -qE '^(text/plain|UTF8_STRING|STRING|TEXT)'; then
  exec @kitty@/bin/kitty @ send-key ctrl+v
fi

exec @kitty@/bin/kitty @ action paste_from_clipboard
