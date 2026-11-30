@coreutils@/bin/rm -rf -- @rootsDir@
if [ "${SERVICE_RESULT:-}" = success ]; then
  @coreutils@/bin/rm -f -- @record@
fi
