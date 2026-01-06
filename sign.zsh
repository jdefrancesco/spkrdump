#!/usr/bin/env zsh

set -xeu

codesign -s - -f --timestamp=none ./sysrec
codesign -vvv --deep --strict ./sysrec
