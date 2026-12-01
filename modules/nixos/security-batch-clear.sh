if [ "$SERVICE_RESULT" = success ] && [ "$EXIT_STATUS" = 0 ]; then
  @coreutils@/bin/rm -f -- @recordOf@
fi
