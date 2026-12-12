#!/bin/sh
# Run the ERT suite. Optional argument is an ERT selector: a regexp
# matched against test names, or a test name/substring. Default: all.
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -gt 0 ]; then
  A2UI_TEST_SELECTOR="$1" exec emacs --batch -Q -L . -L test -l ert \
    -l test/a2ui-test.el \
    --eval '(ert-run-tests-batch-and-exit (getenv "A2UI_TEST_SELECTOR"))'
fi
exec emacs --batch -Q -L . -L test -l ert -l test/a2ui-test.el \
  --eval '(ert-run-tests-batch-and-exit t)'
