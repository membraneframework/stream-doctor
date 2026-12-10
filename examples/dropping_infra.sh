#!/usr/bin/env sh
# 9 of every 45 video frames dropped, expect missing video frames
exec "$(dirname "$0")/infra.sh" -vf "select='lt(mod(n,45),36)'" -fps_mode vfr -c:v h264 -b:v 2M -g 60 -c:a copy
