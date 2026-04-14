#!/bin/bash
# MDE Shell — Linux/macOS B64 executor stub
# Uploaded to MDE Library. Invoked by RunScript with Args=<base64-encoded command>
# The B64 payload is UTF-8 encoded (not UTF-16-LE like Windows PS)
echo "$1" | base64 -d | bash 2>&1
exit ${PIPESTATUS[1]}
