#!/bin/bash
cd "$(dirname "$0")"

if [ ! -f stt_api.pid ]; then
    echo "Not running (no PID file)"
    exit 0
fi

PID=$(cat stt_api.pid)
if kill -0 "$PID" 2>/dev/null; then
    kill "$PID"
    echo "Stopped (PID $PID)"
else
    echo "Process $PID not found"
fi
rm -f stt_api.pid
