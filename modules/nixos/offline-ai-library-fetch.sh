export OFFLINE_AI_SOURCES="${OFFLINE_AI_SOURCES:-@home@/Repos/survival-corpus/sources.yaml}"
export OFFLINE_AI_ZIM_DIR="${OFFLINE_AI_ZIM_DIR:-@corpus@/kiwix}"
exec python3 @offline_ai_library_fetch_py@ "$@"
