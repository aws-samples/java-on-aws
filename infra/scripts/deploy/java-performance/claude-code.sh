#!/bin/bash
# =============================================================================
# claude-code.sh — configure Claude Code on the IDE for this workshop: the skills, the
# workspace MCP config (perf-sensor + EKS MCP Server) and the project permissions, so
# Claude Code started from ~/environment finds all three. No cluster needed.
#
# Links each skill that skills.sh installed in ~/environment/skills/ into
# ~/environment/.claude/skills/ (run skills.sh first), writes ~/environment/.mcp.json
# (perf-sensor over streamable-http on localhost:8090, the IDE's port-forward service;
# eks-mcp read-only) and the project permissions. Idempotent.
#
# EKS MCP Server: the awslabs eks-mcp-server over local stdio, pinned to a version,
# WITHOUT --allow-write (the server refuses mutations). Its tool list still shows the
# write tools (apply_yaml, manage_k8s_resource, ...), so the permissions below allow
# only the read tools by name; anything else prompts.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
ENV_DIR="${ENVIRONMENT_DIR:-${HOME}/environment}"
SKILLS_DIR="${ENV_DIR}/skills"
SKILLS_DST="${ENV_DIR}/.claude/skills"
REGION="${AWS_REGION:-us-east-1}"
NS="monitoring"
# renovate: datasource=pypi depName=awslabs.eks-mcp-server
EKS_MCP_VERSION="${EKS_MCP_VERSION:-0.2.5}"   # pinned; bump deliberately (ide/tools.sh prewarms the same version)

# 1. Skills: ~/environment/.claude/skills/<skill> -> ~/environment/skills/<skill>
mkdir -p "${SKILLS_DST}"
for skill in java-on-eks-optimization java-on-eks-checklist; do
  [ -f "${SKILLS_DIR}/${skill}/SKILL.md" ] || { echo "skill ${skill} missing in ${SKILLS_DIR}: run skills.sh first" >&2; exit 1; }
  rm -rf "${SKILLS_DST:?}/${skill}"
  ln -s "${SKILLS_DIR}/${skill}" "${SKILLS_DST}/${skill}"
  echo "linked skill: ${SKILLS_DST}/${skill} -> ${SKILLS_DIR}/${skill}"
done

# 2. ~/environment/.mcp.json
cat > "${ENV_DIR}/.mcp.json" <<EOF
{
  "mcpServers": {
    "perf-sensor": {
      "type": "streamable-http",
      "url": "http://localhost:8090/mcp"
    },
    "eks-mcp": {
      "command": "uvx",
      "args": [
        "awslabs.eks-mcp-server@${EKS_MCP_VERSION}",
        "--allow-sensitive-data-access"
      ],
      "env": {
        "AWS_REGION": "${REGION}",
        "FASTMCP_LOG_LEVEL": "ERROR"
      }
    }
  }
}
EOF
echo "wrote ${ENV_DIR}/.mcp.json"

# Auto-approve THIS workshop's two .mcp.json servers so the first `claude` in ~/environment
# doesn't show the "new MCP servers found — Enable" prompt. Project-scoped (not global): only
# perf-sensor + eks-mcp, only for this workspace. Relies on folder trust pre-accepted by
# ide/tools.sh. Merge so we don't clobber any existing project settings.
#
# permissions.allow: the read-only sensor (every perf-sensor tool), the eks-mcp READ tools by
# name, file reads, and edits — so the investigate -> explain -> apply loop runs without
# prompts. permissions.deny closes the ways the agent could widen its own scope: Bash
# (the participant rolls out; the load runs in its own terminal), edits to the Claude
# configuration itself (.claude/**, .mcp.json), to the skills (skills/**) or to .git/** —
# Edit(path) rules cover the Write tool too — and Agent: a subagent answers out of the
# skill's sight, and its
# hand-off text ("I'll be notified when the agent completes") ended up in an answer.
# Everything not listed prompts.
python3 - "${ENV_DIR}/.claude/settings.json" <<'PY'
import json, os, sys
path = sys.argv[1]
data = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except Exception:
        data = {}
servers = set(data.get("enabledMcpjsonServers", []))
servers.update(["perf-sensor", "eks-mcp"])
data["enabledMcpjsonServers"] = sorted(servers)
perms = data.setdefault("permissions", {})
allow = [r for r in perms.get("allow", []) if r != "mcp__eks-mcp"]   # replace the blanket eks-mcp grant
for rule in ["mcp__perf-sensor",
             "mcp__eks-mcp__list_k8s_resources", "mcp__eks-mcp__get_pod_logs", "mcp__eks-mcp__get_k8s_events",
             "mcp__eks-mcp__get_eks_insights", "mcp__eks-mcp__get_eks_metrics_guidance",
             "mcp__eks-mcp__get_cloudwatch_logs", "mcp__eks-mcp__get_cloudwatch_metrics",
             "mcp__eks-mcp__search_eks_troubleshoot_guide", "mcp__eks-mcp__list_api_versions",
             "Read", "Grep", "Glob", "Edit", "Write"]:
    if rule not in allow:
        allow.append(rule)
perms["allow"] = allow
# Path deny rules are Edit(path) only: they cover every file-editing tool, and Claude Code
# rejects Write(path) rules at startup. Drop any Write(...) entries left by an earlier run.
deny = [r for r in perms.get("deny", []) if not r.startswith("Write(")]
for rule in ["Bash", "Agent",
             "Edit(.claude/**)", "Edit(.mcp.json)", "Edit(skills/**)", "Edit(**/.git/**)",
             "mcp__eks-mcp__apply_yaml", "mcp__eks-mcp__manage_k8s_resource", "mcp__eks-mcp__manage_eks_stacks",
             "mcp__eks-mcp__add_inline_policy", "mcp__eks-mcp__generate_app_manifest"]:
    if rule not in deny:
        deny.append(rule)
perms["deny"] = deny
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PY
echo "wrote ${ENV_DIR}/.claude/settings.json (MCP servers enabled; allow: sensor, eks-mcp read tools, read, edit; deny: Bash, Agent, config and skill edits, eks-mcp write tools)"

# No workspace CLAUDE.md: the app repo documents itself (unicorn-store-spring/AGENTS.md).
# --allow-sensitive-data-access is required for get_pod_logs / get_k8s_events (read-only;
# --allow-write is NOT passed, so the server refuses mutations even if a write tool is
# called). Auth uses the IDE role (default iam mode). uv/uvx and the eks-mcp package are
# installed and prewarmed by ide/tools.sh (install_uv) during base bootstrap.

echo
echo "Next:"
echo "  # the sensor is on localhost:8090 (systemd perf-sensor-port-forward, from perf-sensor.sh install)"
echo "  cd ${ENV_DIR} && claude   # skills + .mcp.json are picked up from here"
