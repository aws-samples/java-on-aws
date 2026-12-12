#!/bin/bash
# =============================================================================
# code-server.sh — installs code-server on the IDE (run as root by bootstrap.sh when
# IDE_TYPE=code-server). Needs IDE_PASSWORD.
#
# Installs the pinned release to /opt/code-server (command: /usr/local/bin/code-server),
# writes ~/.config/code-server/config.yaml (127.0.0.1:8889, password login with the
# SHA-256 of IDE_PASSWORD) and the code-server@ systemd service, the shared user settings
# and extensions (settings.sh) plus the code-server keys below, and Caddy on port 80:
#   /?tkn=<IDE_PASSWORD>  sets code-server's session cookie and redirects to the folder,
#                         so IdeUrl opens the IDE without the login page
#   /ports/<port>/        code-server's /proxy/<port>/ (signed-in only), the path the
#                         Ports view and the apps use
# =============================================================================
set -e

# renovate: datasource=github-releases depName=coder/code-server extractVersion=^v(?<version>.+)$
CODE_SERVER_VERSION="4.150.0"
CODE_SERVER_DIR="/opt/code-server"
CODE_SERVER_USER="ec2-user"
CODE_SERVER_PORT="8889"
IDE_TYPE="code-server"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/functions.sh"
source "${SCRIPT_DIR}/settings.sh"

# Kubernetes Tools 2.x needs VS Code 1.146 or later; the shared list keeps the version Code Editor 1.108 runs
KUBERNETES_TOOLS_VERSION="2.0.0"
EXTENSIONS=$(echo "$EXTENSIONS" | sed "s/ms-kubernetes-tools\.vscode-kubernetes-tools@[^,]*/ms-kubernetes-tools.vscode-kubernetes-tools@${KUBERNETES_TOOLS_VERSION}/")
# Settings code-server needs on top of IDE_SETTINGS (Code Editor has no AI features in its build)
CODE_SERVER_SETTINGS='{
  "extensions.autoUpdate": false,
  "extensions.autoCheckUpdates": false,
  "chat.disableAIFeatures": true,
  "chat.agent.enabled": false,
  "chat.commandCenter.enabled": false,
  "workbench.settings.showAISearchToggle": false,
  "workbench.secondarySideBar.defaultVisibility": "hidden"
}'

install_code_server() {
    log_info "Installing code-server ${CODE_SERVER_VERSION}..."

    local arch
    arch=$([ "$(uname -m)" = "aarch64" ] && echo "arm64" || echo "amd64")
    local url="https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/code-server-${CODE_SERVER_VERSION}-linux-${arch}.tar.gz"

    retry_critical "code-server ${CODE_SERVER_VERSION} download" \
        "curl -fsSL '$url' -o /tmp/code-server.tar.gz"
    rm -rf "$CODE_SERVER_DIR"
    mkdir -p "$CODE_SERVER_DIR"
    tar -xzf /tmp/code-server.tar.gz -C "$CODE_SERVER_DIR" --strip-components=1
    rm -f /tmp/code-server.tar.gz
    ln -sf "$IDE_CLI" /usr/local/bin/code-server

    install_with_version "code-server" "test -x '$IDE_CLI'" "jq -r .version '$CODE_SERVER_DIR/package.json'"
}

configure_code_server() {
    log_info "Configuring code-server..."

    local config_dir="/home/${CODE_SERVER_USER}/.config/code-server"
    local hashed
    hashed=$(printf '%s' "$IDE_PASSWORD" | sha256sum | awk '{print $1}')

    sudo -u $CODE_SERVER_USER mkdir -p "$config_dir"
    (umask 077; sudo -u $CODE_SERVER_USER tee "$config_dir/config.yaml" >/dev/null <<EOF
bind-addr: 127.0.0.1:${CODE_SERVER_PORT}
auth: password
hashed-password: "${hashed}"
cert: false
disable-telemetry: true
disable-update-check: true
disable-getting-started-override: true
disable-workspace-trust: true
EOF
    )
    chmod 600 "$config_dir/config.yaml"
}

configure_code_server_service() {
    log_info "Configuring code-server systemd service..."

    cat > /etc/systemd/system/code-server@.service <<EOF
[Unit]
Description=code-server
After=network.target

[Service]
Type=exec
User=%i
Environment=VSCODE_PROXY_URI=./ports/{{port}}/
ExecStart=${IDE_CLI} --config /home/%i/.config/code-server/config.yaml /home/%i/environment
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF

    systemctl daemon-reload
    systemctl enable --now code-server@${CODE_SERVER_USER}
    echo "✅ code-server service configured"
}

log_info "Starting code-server setup..."

sudo -u $CODE_SERVER_USER mkdir -p /home/${CODE_SERVER_USER}/environment

install_code_server
configure_code_server
log_info "Configuring code-server settings..."
write_ide_settings "$CODE_SERVER_USER" "$CODE_SERVER_SETTINGS"
configure_code_server_service

log_info "Installing extensions..."
install_ide_extensions "$IDE_CLI" "$CODE_SERVER_USER"

configure_default_workspace "$IDE_DATA_DIR/coder.json" "$CODE_SERVER_USER"

SESSION_COOKIE=$(printf '%s' "$IDE_PASSWORD" | sha256sum | awk '{print $1}')
install_caddy ":80 {
  @token query tkn=${IDE_PASSWORD}
  handle @token {
    header Set-Cookie \"code-server-session=${SESSION_COOKIE}; Path=/; HttpOnly; Secure; SameSite=Lax\"
    redir {path}?folder={query.folder} 302
  }
  handle /ports/* {
    uri replace /ports/ /proxy/ 1
    reverse_proxy 127.0.0.1:${CODE_SERVER_PORT}
  }
  handle {
    reverse_proxy 127.0.0.1:${CODE_SERVER_PORT}
  }
}"

log_info "code-server setup completed"
