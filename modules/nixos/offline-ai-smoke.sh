export OFFLINE_AI_UNIT="${OFFLINE_AI_UNIT:-@unit@}"
# Every model unit: the smoke skips the night while any other than its
# own is up, instead of switching the operator's session away from it.
export OFFLINE_AI_MODEL_UNITS="${OFFLINE_AI_MODEL_UNITS:-@models@}"
exec python3 @offline_ai_smoke_py@ "$@"
