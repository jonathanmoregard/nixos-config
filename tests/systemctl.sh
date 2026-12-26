echo "systemctl $*" >> "$FAKE_LOG"
unit=${*: -1}
case " ${FAKE_ACTIVE_UNITS:-} " in *" $unit "*) echo active; exit 0 ;; esac
case "${FAKE_UNIT_STATE:-inactive}" in
  inactive) echo inactive; exit 3 ;;
  *) echo "Failed to connect to bus" >&2; exit 1 ;;
esac
