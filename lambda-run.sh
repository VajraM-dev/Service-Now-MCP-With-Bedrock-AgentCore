#!/bin/sh
# Lambda handler, shipped into the package as run.sh: the Web Adapter execs this and then
# proxies each invocation to the HTTP server it starts. Both lines exist only because of
# Lambda -- /var/task is read-only, so anything caching under $HOME crashes, and the port
# has to match wherever the adapter is looking.
export HOME=/tmp
export PORT=${AWS_LWA_PORT:-${PORT:-8080}}
exec python3 server.py
