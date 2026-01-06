#!/usr/bin/env zsh

set -xeu

codesign -s - -f --timestamp=none ./spkrdump
codesign -vvv --deep --strict ./spkrdump
