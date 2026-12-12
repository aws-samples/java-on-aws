#!/bin/bash
# =============================================================================
# Common IDE settings - sourced by bootstrap.sh, code-editor.sh and code-server.sh.
# Both editors get the same user settings, extensions, default folder, terminal layout and
# Caddy setup; the editor scripts add only what is specific to their editor.
#
# Terminal layout, the same in every workshop: the IDE opens a zsh terminal in ~/environment
# in the editor area (the Agent terminal, workbench.startupEditor), and the user-level task
# "Shell" (tasks.json, runOn folderOpen) opens the Shell terminal in the bottom panel each
# time the IDE opens. task.allowAutomaticTasks runs the task without asking;
# terminal.integrated.environmentChangesIndicator off keeps the warning badge off terminals
# an agent extension asks to relaunch; the secondary side bar, which opens empty, is hidden.
#
# Sets, for the editor in IDE_TYPE (code-server or code-editor, default code-server):
#   IDE_DATA_DIR  the editor's data folder (coder.json, User/)
#   IDE_USER_DIR  the editor's user settings folder (settings.json, tasks.json)
#   IDE_CLI       the editor's command line (extensions; opens files from its terminals)
# Sourcing this file only defines variables and functions.
# =============================================================================

# Extensions to install, as <id>@<version>. Kubernetes Tools 2.x needs VS Code 1.146 or later:
# with IDE_TYPE=code-editor (Code Editor 1.108) use ms-kubernetes-tools.vscode-kubernetes-tools@1.3.29
EXTENSIONS="vscjava.vscode-java-pack@0.31.2,ms-azuretools.vscode-docker@2.0.0,ms-kubernetes-tools.vscode-kubernetes-tools@2.0.0,vmware.vscode-boot-dev-pack@0.2.2"

# Extensions to uninstall (pre-installed but unwanted)
EXTENSIONS_UNINSTALL="AmazonWebServices.aws-toolkit-vscode,AmazonWebServices.amazon-q-vscode"

# Default workspace folder
DEFAULT_WORKSPACE="/home/ec2-user/environment"

case "${IDE_TYPE:-code-server}" in
    code-editor)
        IDE_DATA_DIR="/home/ec2-user/.code-editor-server/data"
        IDE_CLI="/home/ec2-user/.local/bin/code-editor-server"
        ;;
    *)
        IDE_DATA_DIR="/home/ec2-user/.local/share/code-server"
        IDE_CLI="/opt/code-server/bin/code-server"
        ;;
esac
IDE_USER_DIR="${IDE_DATA_DIR}/User"

# User settings for both editors
IDE_SETTINGS='{
  "workbench.colorTheme": "Quiet Light",
  "security.workspace.trust.enabled": false,
  "workbench.startupEditor": "terminal",
  "workbench.secondarySideBar.defaultVisibility": "hidden",
  "task.allowAutomaticTasks": "on",
  "terminal.integrated.environmentChangesIndicator": "off",
  "update.mode": "none",
  "telemetry.telemetryLevel": "off",
  "terminal.integrated.defaultProfile.linux": "zsh",
  "redhat.telemetry.enabled": false,
  "java.configuration.checkProjectSettingsExclusions": false,
  "java.help.firstView": "none",
  "java.help.showReleaseNotes": false,
  "java.compile.nullAnalysis.mode": "disabled",
  "java.recommendations.dependency.analytics.show": false
}'

# User-level tasks: the Shell terminal in the bottom panel, opened with the folder
IDE_TASKS='{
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
}'

# =============================================================================
# Shared Functions
# =============================================================================

# Write the user settings (IDE_SETTINGS plus the editor's own keys) and the Shell task
# Usage: write_ide_settings <user> [extra_settings_json]
write_ide_settings() {
    local user="$1"
    local extra="${2:-}"
    [ -n "$extra" ] || extra='{}'

    sudo -u "$user" mkdir -p "$IDE_USER_DIR"
    jq -n --argjson base "$IDE_SETTINGS" --argjson extra "$extra" '$base + $extra' \
        | sudo -u "$user" tee "$IDE_USER_DIR/settings.json" >/dev/null
    printf '%s\n' "$IDE_TASKS" | sudo -u "$user" tee "$IDE_USER_DIR/tasks.json" >/dev/null
}

# Install Caddy on port 80 with the given site configuration
# Usage: install_caddy <caddyfile_content>
install_caddy() {
    local caddyfile="$1"

    log_info "Installing Caddy..."
    retry_critical "Caddy repository" "dnf copr enable -y -q @caddy/caddy epel-9-x86_64"
    retry_critical "Caddy" "dnf install -y -q caddy"
    retry_critical "Caddy service" "systemctl enable --now caddy"

    printf '%s\n' "$caddyfile" > /etc/caddy/Caddyfile
    chown root:caddy /etc/caddy/Caddyfile
    chmod 640 /etc/caddy/Caddyfile

    systemctl restart caddy
    echo "✅ Caddy configured"
}

# Uninstall extensions using provided binary
# Usage: uninstall_ide_extensions <binary_command> <user>
uninstall_ide_extensions() {
    local binary_cmd="$1"
    local user="$2"

    echo "Uninstalling unwanted extensions using: $binary_cmd"

    IFS=',' read -ra extension_array <<< "$EXTENSIONS_UNINSTALL"
    for extension in "${extension_array[@]}"; do
        extension=$(echo "$extension" | xargs)
        if [ -n "$extension" ]; then
            echo "Uninstalling extension: $extension"
            sudo -u $user $binary_cmd --uninstall-extension $extension 2>/dev/null || true
        fi
    done
}

# Install extensions using provided binary
# Usage: install_ide_extensions <binary_command> <user>
install_ide_extensions() {
    local binary_cmd="$1"
    local user="$2"

    # First uninstall unwanted extensions
    uninstall_ide_extensions "$binary_cmd" "$user"

    echo "Installing IDE extensions using: $binary_cmd"

    IFS=',' read -ra extension_array <<< "$EXTENSIONS"
    for extension in "${extension_array[@]}"; do
        extension=$(echo "$extension" | xargs)
        if [ -n "$extension" ]; then
            echo "Installing extension: $extension"
            if command -v retry_optional >/dev/null 2>&1; then
                retry_optional "Extension $extension" \
                    "sudo -u $user $binary_cmd --install-extension $extension --force" || true
            else
                if sudo -u $user $binary_cmd --install-extension $extension --force 2>/dev/null; then
                    echo "✅ Success: Extension $extension"
                else
                    echo "⚠️  Warning: Extension $extension failed (continuing)"
                fi
            fi
        fi
    done
}

# Configure default workspace
# Usage: configure_default_workspace <coder_json_path> <user>
configure_default_workspace() {
    local coder_json_path="$1"
    local user="$2"

    if [ ! -f "$coder_json_path" ]; then
        echo "Configuring default workspace: $DEFAULT_WORKSPACE"
        sudo -u $user mkdir -p "$(dirname "$coder_json_path")"
        echo "{ \"query\": { \"folder\": \"$DEFAULT_WORKSPACE\" } }" | sudo -u $user tee "$coder_json_path" >/dev/null
    fi
}
