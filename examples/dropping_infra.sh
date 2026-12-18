#!/usr/bin/env sh
# every 5 s drops 20 video frames in a row and then 5 more twice, expect missing video frames
exec "$(dirname "$0")/infra.sh" -vf "select='not(between(mod(n,150),30,49)+between(mod(n,150),85,89)+between(mod(n,150),120,124))'" -fps_mode vfr -c:v h264 -b:v 2M -g 60 -c:a copy
