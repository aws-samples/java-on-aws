#!/bin/bash
# retry_command <attempts> <delay-seconds> <FAIL|LOG> <name> <cmd...>
# Runs cmd (joined and eval'd, so it may hold redirections) until it succeeds. The wait
# starts at delay seconds and doubles after each failed attempt (5 s: 5, 10, 20, 40).
# After the last failed attempt FAIL exits 1, LOG returns 1.
# Sourcing this file only defines the function.

retry_command() {
    local max_attempts="$1"
    local delay="$2"
    local fail_mode="$3"
    local tool_name="$4"
    shift 4
    local cmd="$*"

    for attempt in $(seq 1 $max_attempts); do
        if eval "$cmd"; then
            echo "✅ Success: $tool_name"
            return 0
        fi
        echo "❌ Failed attempt $attempt/$max_attempts: $tool_name"

        if [ $attempt -lt $max_attempts ]; then
            echo "Waiting ${delay}s before retry..."
            sleep $delay
            delay=$((delay * 2))
        fi
    done

    if [ "$fail_mode" = "FAIL" ]; then
        echo "💥 FATAL: $tool_name failed after $max_attempts attempts"
        exit 1
    else
        echo "⚠  WARNING: $tool_name failed after $max_attempts attempts (continuing)"
        return 1
    fi
}
