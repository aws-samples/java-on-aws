#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/functions.sh"

# Architecture detection
if [ -z "$ARCH" ]; then
    ARCH=$(uname -m)
fi

case $ARCH in
    aarch64|ARM64|arm64)
        ARCH_UNAME="aarch64"
        ARCH_K8S="arm64"
        ARCH_SAM="arm64"
        ARCH_GENERIC="arm64"
        ARCH_YQ="arm64"
        ;;
    *)
        ARCH_UNAME="x86_64"
        ARCH_K8S="amd64"
        ARCH_SAM="x86_64"
        ARCH_GENERIC="x86_64"
        ARCH_YQ="amd64"
        ;;
esac

echo "Architecture: ARCH=$ARCH, ARCH_UNAME=$ARCH_UNAME, ARCH_K8S=$ARCH_K8S"

# Version definitions (managed by Renovate)
JAVA_VERSION="25"
# renovate: datasource=github-releases depName=nvm-sh/nvm extractVersion=^v(?<version>.+)$
NVM_VERSION="0.41.0"
# renovate: datasource=node-version depName=node
NODE_VERSION="26.15.0"
# renovate: datasource=npm depName=aws-cdk
CDK_CLI_VERSION="2.1149.0"
# renovate: datasource=npm depName=artillery
ARTILLERY_VERSION="2.0.34"
# renovate: datasource=maven depName=org.apache.maven:apache-maven
MAVEN_VERSION="3.10.3"
# renovate: datasource=github-releases depName=aws/aws-sam-cli extractVersion=^v(?<version>.+)$
SAM_CLI_VERSION="1.174.1"
# renovate: datasource=github-tags depName=aws/session-manager-plugin versioning=loose
SESSION_MANAGER_PLUGIN_VERSION="1.2.896.0"
# renovate: datasource=github-releases depName=kubernetes/kubernetes extractVersion=^v(?<version>.+)$
KUBECTL_VERSION="1.37.4"
# renovate: datasource=github-releases depName=helm/helm extractVersion=^v(?<version>.+)$
HELM_VERSION="4.3.3"
# renovate: datasource=github-releases depName=awslabs/eks-node-viewer extractVersion=^v(?<version>.+)$
EKS_NODE_VIEWER_VERSION="0.7.4"
# renovate: datasource=github-releases depName=derailed/k9s extractVersion=^v(?<version>.+)$
K9S_VERSION="0.60.0"
# renovate: datasource=github-releases depName=keidarcy/e1s extractVersion=^v(?<version>.+)$
E1S_VERSION="2.1.0"
# renovate: datasource=github-releases depName=awslabs/soci-snapshotter extractVersion=^v(?<version>.+)$
SOCI_VERSION="0.16.1"
# renovate: datasource=github-releases depName=mikefarah/yq extractVersion=^v(?<version>.+)$
YQ_VERSION="4.54.3"
# renovate: datasource=github-releases depName=direnv/direnv extractVersion=^v(?<version>.+)$
DIRENV_VERSION="2.38.2"
# renovate: datasource=pypi depName=uv
UV_VERSION="0.13.13"
# renovate: datasource=pypi depName=awslabs.eks-mcp-server
EKS_MCP_VERSION="${EKS_MCP_VERSION:-0.2.5}"
# renovate: datasource=custom.kiro-cli depName=kiro-cli
KIRO_CLI_VERSION="3.10.2"
# renovate: datasource=npm depName=@anthropic-ai/claude-code
CLAUDE_CODE_VERSION="2.1.332"

cd /tmp

# libuv io_uring causes issues on some kernels
export UV_USE_IO_URING=0

install_java() {
    log_info "Installing Java versions 8, 17, 21, 25 and setting ${JAVA_VERSION} as default..."
    retry_critical "Java versions (8,17,21,25)" \
        "sudo dnf install -y -q java-1.8.0-amazon-corretto-devel java-17-amazon-corretto-devel java-21-amazon-corretto-devel java-25-amazon-corretto-devel >/dev/null"

    JAVA_ARCH_PATH="java-${JAVA_VERSION}-amazon-corretto.${ARCH_UNAME}"
    sudo update-alternatives --set java /usr/lib/jvm/${JAVA_ARCH_PATH}/bin/java
    sudo update-alternatives --set javac /usr/lib/jvm/${JAVA_ARCH_PATH}/bin/javac

    JAVA_HOME=/usr/lib/jvm/${JAVA_ARCH_PATH}
    echo "export JAVA_HOME=${JAVA_HOME}" | sudo tee -a /etc/profile.d/workshop.sh >/dev/null
    java -version
}

install_nodejs() {
    log_info "Installing Node.js ${NODE_VERSION} and tools..."
    retry_critical "NVM ${NVM_VERSION}" \
        "rm -rf \"\$HOME/.nvm\" && curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v${NVM_VERSION}/install.sh -o /tmp/nvm-install.sh && bash /tmp/nvm-install.sh && [ -s \"\$HOME/.nvm/nvm.sh\" ]"

    export NVM_DIR="$HOME/.nvm"
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

    retry_critical "Node.js ${NODE_VERSION}" "nvm install ${NODE_VERSION}"
    install_with_version "Node.js runtime" "node --version >/dev/null && npm --version >/dev/null" "echo node \$(node --version), npm \$(npm --version)"
    retry_critical "CDK ${CDK_CLI_VERSION}" "npm install -g aws-cdk@${CDK_CLI_VERSION}"
    retry_critical "Artillery ${ARTILLERY_VERSION}" "npm install -g artillery@${ARTILLERY_VERSION}"
}

install_maven() {
    log_info "Installing Maven ${MAVEN_VERSION}..."
    local mvn_foldername=apache-maven-${MAVEN_VERSION}
    local mvn_filename=apache-maven-${MAVEN_VERSION}-bin.tar.gz
    local mvn_url="https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/${mvn_filename}"

    retry_critical "Maven ${MAVEN_VERSION}" "curl -fsS -4 -L '$mvn_url' | tar -xz"
    sudo mv "$mvn_foldername" /usr/lib/maven
    echo "export M2_HOME=/usr/lib/maven" | sudo tee -a /etc/profile.d/workshop.sh >/dev/null
    echo "export PATH=\${PATH}:\${M2_HOME}/bin" | sudo tee -a /etc/profile.d/workshop.sh >/dev/null
    sudo ln -s /usr/lib/maven/bin/mvn /usr/local/bin
}

install_aws_tools() {
    log_info "Installing AWS SAM CLI ${SAM_CLI_VERSION} for ${ARCH_SAM}..."
    retry_critical "AWS SAM CLI download" \
        "curl -fsSL 'https://github.com/aws/aws-sam-cli/releases/download/v${SAM_CLI_VERSION}/aws-sam-cli-linux-${ARCH_SAM}.zip' -o 'aws-sam-cli-linux-${ARCH_SAM}.zip'"
    unzip -q aws-sam-cli-linux-${ARCH_SAM}.zip -d sam-installation
    install_with_version "AWS SAM CLI" "sudo ./sam-installation/install --update" "/usr/local/bin/sam --version | awk '{print \$4}'"
    rm -rf ./sam-installation/ aws-sam-cli-linux-${ARCH_SAM}.zip

    log_info "Installing Session Manager Plugin ${SESSION_MANAGER_PLUGIN_VERSION} for ${ARCH_UNAME}..."
    if [ "$ARCH_UNAME" = "aarch64" ]; then
        SSM_ARCH="linux_arm64"
    else
        SSM_ARCH="linux_64bit"
    fi
    retry_critical "Session Manager Plugin download" \
        "curl -fsSL 'https://s3.amazonaws.com/session-manager-downloads/plugin/${SESSION_MANAGER_PLUGIN_VERSION}/${SSM_ARCH}/session-manager-plugin.rpm' -o session-manager-plugin.rpm"
    retry_critical "Session Manager Plugin ${SESSION_MANAGER_PLUGIN_VERSION}" "sudo dnf -q install -y session-manager-plugin.rpm"
    rm session-manager-plugin.rpm
}

install_kubernetes_tools() {
    log_info "Installing kubectl ${KUBECTL_VERSION} for ${ARCH_K8S}..."
    download_and_verify "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${ARCH_K8S}/kubectl" "kubectl" "kubectl ${KUBECTL_VERSION}"
    chmod +x ./kubectl
    mkdir -p $HOME/bin && cp ./kubectl $HOME/bin/kubectl && export PATH=$PATH:$HOME/bin
    echo "export PATH=\$PATH:\$HOME/bin" | sudo tee -a /etc/profile.d/workshop.sh >/dev/null
    kubectl completion bash >> ~/.bash_completion

    log_info "Installing Helm ${HELM_VERSION}..."
    retry_critical "Helm ${HELM_VERSION}" \
        "curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 && chmod 700 get_helm.sh && ./get_helm.sh --version v${HELM_VERSION}"
    helm completion bash >> ~/.bash_completion

    log_info "Installing eks-node-viewer ${EKS_NODE_VIEWER_VERSION} for ${ARCH_GENERIC}..."
    download_and_verify "https://github.com/awslabs/eks-node-viewer/releases/download/v${EKS_NODE_VIEWER_VERSION}/eks-node-viewer_Linux_${ARCH_GENERIC}" "eks-node-viewer" "eks-node-viewer ${EKS_NODE_VIEWER_VERSION}"
    chmod +x eks-node-viewer
    sudo mv eks-node-viewer /usr/local/bin

    log_info "Installing k9s ${K9S_VERSION}..."
    mkdir -p "$HOME/.local/bin"
    export PATH="$HOME/.local/bin:$PATH"
    if retry_optional "k9s ${K9S_VERSION} download" \
        "curl -fsSL 'https://github.com/derailed/k9s/releases/download/v${K9S_VERSION}/k9s_Linux_${ARCH_K8S}.tar.gz' -o /tmp/k9s.tar.gz"; then
        tar -xzf /tmp/k9s.tar.gz -C "$HOME/.local/bin" k9s && rm -f /tmp/k9s.tar.gz
    fi

    log_info "Installing e1s ${E1S_VERSION}..."
    if retry_optional "e1s ${E1S_VERSION} download" \
        "curl -fsSL 'https://github.com/keidarcy/e1s/releases/download/v${E1S_VERSION}/e1s_${E1S_VERSION}_linux_${ARCH_K8S}.tar.gz' -o /tmp/e1s.tar.gz"; then
        tar -xzf /tmp/e1s.tar.gz -C "$HOME/.local/bin" e1s && rm -f /tmp/e1s.tar.gz
    fi
}

install_container_tools() {
    log_info "Installing SOCI snapshotter ${SOCI_VERSION} for ${ARCH_K8S}..."
    download_and_verify "https://github.com/awslabs/soci-snapshotter/releases/download/v$SOCI_VERSION/soci-snapshotter-$SOCI_VERSION-linux-${ARCH_K8S}.tar.gz" "soci-snapshotter-$SOCI_VERSION-linux-${ARCH_K8S}.tar.gz" "SOCI snapshotter ${SOCI_VERSION}"
    sudo tar -C /usr/local/bin -xf soci-snapshotter-$SOCI_VERSION-linux-${ARCH_K8S}.tar.gz soci soci-snapshotter-grpc
    rm soci-snapshotter-$SOCI_VERSION-linux-${ARCH_K8S}.tar.gz

#     sudo tee /etc/docker/daemon.json >/dev/null << EOF
# {
#   "experimental": true,
#   "features": {
#     "containerd-snapshotter": true
#   }
# }
# EOF
#     sudo systemctl restart docker
}

install_utilities() {
    log_info "Installing yq ${YQ_VERSION} for ${ARCH_YQ}..."
    download_and_verify "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${ARCH_YQ}.tar.gz" "yq_linux_${ARCH_YQ}.tar.gz" "yq ${YQ_VERSION}"
    tar xzf yq_linux_${ARCH_YQ}.tar.gz && sudo mv yq_linux_${ARCH_YQ} /usr/bin/yq
    rm yq_linux_${ARCH_YQ}.tar.gz

    log_info "Installing direnv ${DIRENV_VERSION}..."
    retry_critical "direnv ${DIRENV_VERSION}" \
        "curl -fsSL 'https://github.com/direnv/direnv/releases/download/v${DIRENV_VERSION}/direnv.linux-${ARCH_K8S}' -o /tmp/direnv"
    sudo install -m 755 /tmp/direnv /usr/local/bin/direnv && rm -f /tmp/direnv
    mkdir -p ~/.config/direnv
    echo -e '[whitelist]\nprefix = [ "/home/ec2-user/environment" ]' > ~/.config/direnv/direnv.toml
}

install_uv() {
    # uv/uvx — runs the awslabs eks-mcp-server for Claude Code (java-on-amazon-eks).
    # Installing here (base tools) instead of the workshop phase means the package is
    # already on PATH and warmed before the first `claude` session, so eks-mcp connects
    # immediately instead of failing on a cold multi-package download.
    log_info "Installing uv ${UV_VERSION} (uvx) and prewarming eks-mcp-server ${EKS_MCP_VERSION}..."
    retry_critical "uv ${UV_VERSION}" \
        "curl -LsSf https://astral.sh/uv/${UV_VERSION}/install.sh -o /tmp/uv-install.sh && sh /tmp/uv-install.sh"
    export PATH="$HOME/.local/bin:$PATH"
    # Make ~/.local/bin persistent for login shells and zsh (.zshrc sources workshop.sh).
    grep -q '^export PATH=.*\.local/bin' /etc/profile.d/workshop.sh 2>/dev/null \
        || echo "export PATH=\$PATH:\$HOME/.local/bin" | sudo tee -a /etc/profile.d/workshop.sh >/dev/null
    if ! command -v uvx >/dev/null 2>&1; then
        echo "💥 FATAL: uv ${UV_VERSION} installed but uvx is not on PATH"
        exit 1
    fi
    uvx "awslabs.eks-mcp-server@${EKS_MCP_VERSION}" --help >/dev/null 2>&1 \
        && echo "✅ Success: uv $(uv --version 2>/dev/null | awk '{print $2}') (eks-mcp-server prewarmed)" \
        || echo "⚠️  Warning: uv installed but eks-mcp-server prewarm failed"
}

install_kiro_cli() {
    log_info "Installing Kiro CLI ${KIRO_CLI_VERSION}..."
    retry_critical "Kiro CLI ${KIRO_CLI_VERSION}" \
        "curl -fsSL https://cli.kiro.dev/install -o /tmp/kiro_cli_install.sh && bash /tmp/kiro_cli_install.sh --version ${KIRO_CLI_VERSION}"

    if $HOME/.local/bin/kiro-cli --version >/dev/null 2>&1; then
        local version=$($HOME/.local/bin/kiro-cli --version 2>/dev/null | head -1)
        echo "✅ Success: Kiro CLI $version"
    else
        echo "💥 FATAL: Kiro CLI ${KIRO_CLI_VERSION} installed but kiro-cli does not run"
        exit 1
    fi
}

install_claude_code() {
    log_info "Installing Claude Code ${CLAUDE_CODE_VERSION}..."
    # The installer is rate limited at times (HTTP 429 on every attempt within 20 s at stack
    # creation): retry with a growing wait (about 4 min in total), then fall back to the npm
    # package, which comes from the npm registry. Workshops run Claude Code, so the bootstrap
    # stops when neither works.
    local attempt delay=5
    for attempt in 1 2 3 4 5 6 7 8; do
        if curl -fsSL https://claude.ai/install.sh -o /tmp/claude_install.sh && bash /tmp/claude_install.sh "${CLAUDE_CODE_VERSION}"; then
            break
        fi
        echo "❌ Failed attempt ${attempt}/8: Claude Code installer"
        [ "${attempt}" = 8 ] && break
        echo "Waiting ${delay}s before retry..."
        sleep "${delay}"
        delay=$(( delay * 2 > 60 ? 60 : delay * 2 ))
    done
    if ! $HOME/.local/bin/claude --version >/dev/null 2>&1; then
        log_info "Claude Code installer unavailable, installing from npm..."
        if retry_optional "Claude Code (npm)" "npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}"; then
            mkdir -p "$HOME/.local/bin"
            ln -sf "$(npm prefix -g)/bin/claude" "$HOME/.local/bin/claude"
        fi
    fi

    if $HOME/.local/bin/claude --version >/dev/null 2>&1; then
        local version=$($HOME/.local/bin/claude --version 2>/dev/null | head -1)
        echo "✅ Success: Claude Code $version"
    else
        echo "💥 FATAL: Claude Code could not be installed (installer and npm both failed)"
        exit 1
    fi

    # Default config for ALL workshops (not workshop-specific): route Claude Code to
    # Amazon Bedrock, pin the model aliases, and default to Sonnet 5.5 (better rate limits
    # than Opus). Participants can still switch models with /model. Mouse stays enabled
    # (DISABLE_MOUSE=0) so the transcript scrolls with the wheel in the browser terminal.
    # Auto-update is off (DISABLE_AUTOUPDATER=1) so Claude Code stays on CLAUDE_CODE_VERSION.
    log_info "Configuring Claude Code defaults (Bedrock, default model sonnet)..."
    mkdir -p "$HOME/.claude"
    cat > "$HOME/.claude/settings.json" <<EOF
{
  "theme": "dark",
  "model": "sonnet",
  "env": {
    "CLAUDE_CODE_USE_BEDROCK": "1",
    "CLAUDE_CODE_DISABLE_MOUSE": "0",
    "DISABLE_AUTOUPDATER": "1",
    "AWS_REGION": "${AWS_REGION}",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "global.anthropic.claude-sonnet-5-5",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "global.anthropic.claude-opus-5-5",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "global.anthropic.claude-haiku-5-5"
  }
}
EOF

    # Pre-accept Claude Code first-run onboarding so the first `claude` in ~/environment
    # doesn't prompt: theme (hasCompletedOnboarding), Shift+Enter terminal setup
    # (shiftEnterKeyBindingInstalled), and folder trust (projects[dir].hasTrustDialogAccepted).
    # Generic to all workshops (they all open ~/environment). Project MCP-server enablement is
    # workshop-specific and lives with each workshop's .mcp.json (e.g. claude-code.sh), NOT here.
    # Merge instead of overwrite — Claude Code owns ~/.claude.json and writes session state there.
    log_info "Pre-accepting Claude Code onboarding + folder trust for ~/environment..."
    python3 - "$HOME/.claude.json" "$HOME/environment" <<'PY'
import json, os, sys
path, ws = sys.argv[1], sys.argv[2]
data = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except Exception:
        data = {}
data["hasCompletedOnboarding"] = True
data["shiftEnterKeyBindingInstalled"] = True
data.setdefault("hasIdeOnboardingBeenShown", {})["vscode"] = True
data["hasSeenAutoDefaultNotice"] = True
data.setdefault("projects", {}).setdefault(ws, {})["hasTrustDialogAccepted"] = True
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PY
}

install_java
install_nodejs
install_maven
install_aws_tools
install_kubernetes_tools
install_container_tools
install_utilities

source /etc/profile.d/workshop.sh
aws configure set default.region ${AWS_REGION}

install_uv
install_kiro_cli
install_claude_code

if [ -f "${SCRIPT_DIR}/shell.sh" ]; then
    log_info "Setting up shell environment..."
    bash "${SCRIPT_DIR}/shell.sh"
fi

log_info "Development tools setup completed"
