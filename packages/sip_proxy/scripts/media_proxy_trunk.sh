#!/bin/sh

# Wrapper for the multi-provider anchoring trunk (deployed on the
# target host). Rotates the previous log into logs/ with a timestamp,
# starts the binary with stdout+stderr captured to a fresh log file,
# and records the exit status on shutdown.
#
# Deploy layout on the target host:
#   /usr/src/media_proxy/
#       pbx_multi_provider_anchor_trunk    (the ELF binary)
#       media_proxy_trunk.sh               (this file)
#       providers.json                     (fleet config)
#       recorder_trunk.log                 (current log)
#       logs_trunk/                        (rotated logs)
#
# Note: the anchor daemon (media_proxy.service) shares this working
# directory but writes to recorder.log / logs/, so the two services
# don't clobber each other's output on restart.

# Set the working directory
cd /usr/src/media_proxy

# --- Configuration ---
LOG_FILE="recorder_trunk.log"
LOGS_DIR="logs_trunk"
CONFIG_FILE="providers.json"
BINARY="./pbx_multi_provider_anchor_trunk"

# --- Log Backup Logic ---

# Create the logs subdirectory if it doesn't already exist.
mkdir -p "$LOGS_DIR"

# Check if the log file exists from a previous run
if [ -f "$LOG_FILE" ]; then
    # Create a timestamp e.g., 2026-07-21_06-15-42
    TIMESTAMP=$(date +'%Y-%m-%d_%H-%M-%S')

    # Move the existing log file into the logs subfolder with the timestamp
    mv "$LOG_FILE" "${LOGS_DIR}/recorder_${TIMESTAMP}.log"
    echo "Backed up existing log to ${LOGS_DIR}/recorder_${TIMESTAMP}.log"
fi

# --- Application Execution ---

# Log the start time
echo "$(date +'%Y-%m-%d_%H-%M-%S'): Starting application..." > "$LOG_FILE"

# Assemble args. If providers.json exists next to the binary, use it;
# otherwise fall back to the built-in demo defaults.
if [ -f "$CONFIG_FILE" ]; then
    ARGS="--config $CONFIG_FILE"
    echo "$(date +'%Y-%m-%d_%H-%M-%S'): Using config $CONFIG_FILE" >> "$LOG_FILE"
else
    ARGS=""
    echo "$(date +'%Y-%m-%d_%H-%M-%S'): No $CONFIG_FILE found — running with built-in demo fleet" >> "$LOG_FILE"
fi

# Start the application.
# ">>" appends the log to the file.
# "2>&1" redirects Standard Error (stderr, file descriptor 2) to the same place as
# Standard Output (stdout, file descriptor 1), capturing crash/error messages.
$BINARY $ARGS >> "$LOG_FILE" 2>&1

# --- Crash/Exit Status Check ---

# Capture the exit status ($?) of the application
EXIT_STATUS=$?

# Log the exit status
if [ "$EXIT_STATUS" -ne 0 ]; then
    echo "$(date +'%Y-%m-%d_%H-%M-%S'): Application **CRASHED** or exited with status: $EXIT_STATUS" >> "$LOG_FILE"
else
    echo "$(date +'%Y-%m-%d_%H-%M-%S'): Application exited successfully with status: $EXIT_STATUS" >> "$LOG_FILE"
fi

# Propagate the exit status so systemd sees the failure and honours
# Restart=on-failure.
exit $EXIT_STATUS

# End of script
