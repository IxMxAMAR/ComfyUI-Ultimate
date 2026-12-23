#!/usr/bin/env bash
# shellcheck source=helpers.sh
. "$(dirname "$0")/helpers.sh"

START_SH="$(cd "$(dirname "$0")/.." && pwd)/scripts/start.sh"

echo "-- start.sh launch flags"
new_sandbox
# Run only the launch block, with a python that prints the arguments it was given.
mkdir -p "$SANDBOX/bin" "$SANDBOX/ComfyUI"
printf '#!/usr/bin/env bash\necho "ARGV $*"\n' > "$SANDBOX/bin/python"
chmod +x "$SANDBOX/bin/python"
{ echo 'set -u'; sed -n '/^# --- ComfyUI (foreground)/,$p' "$START_SH" | sed "s#^cd /ComfyUI#cd '$SANDBOX/ComfyUI'#"; } > "$SANDBOX/launch.sh"

launch() { PATH="$SANDBOX/bin:$PATH" bash "$SANDBOX/launch.sh" 2>&1 | sed -n 's/^ARGV //p'; }
base="main.py --listen 0.0.0.0 --port 8188"

assert_eq "$(unset COMFY_ARGS; launch)" "$base" "no COMFY_ARGS adds no flags, so Triton stays off"
assert_eq "$(COMFY_ARGS='' launch)" "$base" "empty COMFY_ARGS adds no flags"
assert_eq "$(COMFY_ARGS='--use-sage-attention --fast fp16_accumulation' launch)" \
  "$base --use-sage-attention --fast fp16_accumulation" "COMFY_ARGS is passed through unchanged"
assert_eq "$(COMFY_ARGS='--enable-triton-backend' launch)" \
  "$base --enable-triton-backend" "Triton can be turned on through COMFY_ARGS"
cleanup_sandbox

echo "SUITE_RESULT $TESTS_RUN $TESTS_FAILED $TESTS_SKIPPED"
