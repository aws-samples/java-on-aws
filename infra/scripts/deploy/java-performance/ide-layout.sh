#!/bin/bash
# =============================================================================
# ide-layout.sh — the two terminals of the session, set at bootstrap, nothing in
# ~/environment: the terminal in the editor area (the IDE's startup editor, a zsh in
# ~/environment) is the Agent terminal, where the AI agent runs; a user-level task opens the
# Shell terminal in the bottom panel each time the IDE opens.
#
# Writes tasks.json (task "Shell", runOn folderOpen) in the IDE's user settings folder
# (IDE_USER_DIR from /etc/profile.d/workshop.sh, Code Editor's when unset) and
# sets "task.allowAutomaticTasks": "on" in the user settings (without it the IDE asks
# before running the task) and "terminal.integrated.environmentChangesIndicator": "off" (the
# Claude Code extension asks to relaunch every terminal Claude runs in, which otherwise marks
# the tab with a warning badge for the rest of the session), and hides the secondary side
# bar, which the IDE otherwise opens empty on the right. Runs as ec2-user after
# ide/code-editor.sh or ide/code-server.sh. Idempotent.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"

USER_DIR="${IDE_USER_DIR:-${HOME}/.code-editor-server/data/User}"
SETTINGS="${USER_DIR}/settings.json"
[ -f "${SETTINGS}" ] || { log_error "no IDE user settings at ${SETTINGS} (ide/settings.sh)"; exit 1; }

tmp="$(mktemp)"
jq '. + {"workbench.startupEditor": "terminal", "task.allowAutomaticTasks": "on",
         "terminal.integrated.environmentChangesIndicator": "off",
         "workbench.secondarySideBar.defaultVisibility": "hidden"}' "${SETTINGS}" > "${tmp}"
mv "${tmp}" "${SETTINGS}"

cat > "${USER_DIR}/tasks.json" <<'JSON'
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "Shell",
      "type": "shell",
      "command": "exec zsh -l",
      "isBackground": true,
      "problemMatcher": [],
      "presentation": {"reveal": "always", "panel": "dedicated", "focus": false, "showReuseMessage": false, "echo": false},
      "runOptions": {"runOn": "folderOpen"}
    }
  ]
}
JSON
log_success "IDE layout: Agent terminal in the editor area, Shell terminal in the panel"
