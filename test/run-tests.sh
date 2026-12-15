#!/bin/sh
# Run the ERT suite. Optional argument is an ERT selector: a regexp
# matched against test names, or a test name/substring. Default: all.
set -eu
cd "$(dirname "$0")/.."
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
if [ ! -f "$VUI_DIR/vui.el" ]; then
  echo "vui.el not found in $VUI_DIR (set VUI_DIR to your vui.el checkout)" >&2
  exit 1
fi
if [ "$#" -gt 0 ]; then
  A2UI_TEST_SELECTOR="$1" exec emacs --batch -Q -L . -L "$VUI_DIR" -L test \
    -l ert -l test/a2ui-test.el \
    --eval '(ert-run-tests-batch-and-exit (getenv "A2UI_TEST_SELECTOR"))'
fi
exec emacs --batch -Q -L . -L "$VUI_DIR" -L test -l ert -l test/a2ui-test.el \
  --eval '(ert-run-tests-batch-and-exit t)'
