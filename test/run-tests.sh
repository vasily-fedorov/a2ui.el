#!/bin/sh
# Run the ERT suite. Optional argument is an ERT selector regexp.
set -eu
cd "$(dirname "$0")/.."
exec emacs --batch -Q -L . -L test -l ert -l test/a2ui-test.el \
  --eval "(ert-run-tests-batch-and-exit \"${1:-.}\")"
