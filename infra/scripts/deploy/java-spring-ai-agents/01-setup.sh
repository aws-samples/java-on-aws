#!/usr/bin/env bash
# Prepares the two source trees a participant has after the build pages:
#   ~/environment/aiagent    a copy of apps/aiagent, the agent as the Create .. Security pages leave it
#   ~/environment/mcpserver  apps/unicorn-store-spring with the MCP Server page's edits (yq, sed, UnicornTools.java)
# Arguments: [--force]  replace existing source trees; without it, existing trees are kept as they are.
# Side effects: writes the two directories and AIAGENT_SOURCE_READY / MCPSERVER_SOURCE_READY in the suite
# state file. Does not initialize Git repositories. static/config.json keeps empty Cognito IDs until
# 05-security.sh writes them.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

FORCE=false
if [[ "${1:-}" == "--force" ]]; then FORCE=true; shift; fi
(($# == 0)) || die "Usage: 01-setup.sh [--force]"
print_prerequisites "rsync, yq, GNU sed, and the checked-out java-on-aws applications"
init_context
require_cmd rsync
require_cmd yq
sed --version 2>/dev/null | grep -q 'GNU sed' || die "GNU sed is required: the MCP Server page's commands use GNU sed syntax"

AI_SEED="${REPO_ROOT}/apps/aiagent"
MCP_SEED="${REPO_ROOT}/apps/unicorn-store-spring"
[[ -d "${AI_SEED}" ]] || die "AI-agent source not found: ${AI_SEED}"
[[ -d "${MCP_SEED}" ]] || die "MCP server source not found: ${MCP_SEED}"

prepare_destination() {
  local destination="$1" label="$2"
  if [[ -d "${destination}" && "${FORCE}" != true ]]; then
    log "Preserving existing ${label}: ${destination} (use --force to replace it)"
    return 1
  fi
  mkdir -p "${destination}"
  return 0
}

if prepare_destination "${AIAGENT_DIR}" "AI-agent directory"; then
  rsync -a --delete "${AI_SEED}/" "${AIAGENT_DIR}/" --exclude .git --exclude target
  state_set AIAGENT_SOURCE_READY true
  log "Copied ${AI_SEED} to ${AIAGENT_DIR}"
fi

if prepare_destination "${MCPSERVER_DIR}" "MCP-server directory"; then
  # Copy the Unicorn Store application sources (MCP Server page)
  rsync -aq --delete "${MCP_SEED}/" "${MCPSERVER_DIR}" \
    --exclude .git --exclude target --exclude src/test

  # Updating the configuration (MCP Server page)
  yq -i '.spring.ai.mcp.server.name = "unicorn-store-spring" |
  .spring.ai.mcp.server.version = "1.0.0" |
  .spring.ai.mcp.server.protocol = "STREAMABLE" |
  .logging.level."org.springframework.ai" = "DEBUG"' \
  "${MCPSERVER_DIR}/src/main/resources/application.yaml"

  # Adding dependencies (MCP Server page)
  sed -i '/<dependencyManagement>/,/<\/dependencyManagement>/ {
    /<dependencies>/a\
            <dependency>\
                <groupId>org.springframework.ai</groupId>\
                <artifactId>spring-ai-bom</artifactId>\
                <version>2.1.0</version>\
                <type>pom</type>\
                <scope>import</scope>\
            </dependency>
}' "${MCPSERVER_DIR}/pom.xml"

  sed -i '/<!-- Spring Boot starters -->/i\
        <dependency>\
            <groupId>org.springframework.ai</groupId>\
            <artifactId>spring-ai-starter-mcp-server-webmvc</artifactId>\
        </dependency>
' "${MCPSERVER_DIR}/pom.xml"

  grep -q '<artifactId>spring-ai-bom</artifactId>' "${MCPSERVER_DIR}/pom.xml" || \
    die "The Spring AI BOM was not added to ${MCPSERVER_DIR}/pom.xml"
  grep -q '<artifactId>spring-ai-starter-mcp-server-webmvc</artifactId>' "${MCPSERVER_DIR}/pom.xml" || \
    die "The MCP server starter was not added to ${MCPSERVER_DIR}/pom.xml"

  # Creating the tools (MCP Server page)
  cat <<'EOF' > "${MCPSERVER_DIR}/src/main/java/com/unicorn/store/service/UnicornTools.java"
package com.unicorn.store.service;

import org.springframework.ai.tool.annotation.Tool;
import org.springframework.ai.tool.ToolCallbackProvider;
import org.springframework.ai.tool.method.MethodToolCallbackProvider;
import org.springframework.context.annotation.Bean;
import org.springframework.stereotype.Component;
import java.util.List;
import com.unicorn.store.model.Unicorn;

@Component
public class UnicornTools {
    private final UnicornService unicornService;

    public UnicornTools(UnicornService unicornService) {
        this.unicornService = unicornService;
    }

    @Bean
    public ToolCallbackProvider unicornToolsProvider(UnicornTools unicornTools) {
        return MethodToolCallbackProvider.builder()
                .toolObjects(unicornTools)
                .build();
    }

    @Tool(description = "Create a new unicorn in the unicorn store.")
    public Unicorn createUnicorn(Unicorn unicorn) {
        return unicornService.createUnicorn(unicorn);
    }

    @Tool(description = "Get a list of all unicorns in the unicorn store")
    public List<Unicorn> getAllUnicorns(String... parameters) {
        return unicornService.getAllUnicorns();
    }
}
EOF
  state_set MCPSERVER_SOURCE_READY true
  log "Prepared ${MCPSERVER_DIR} from ${MCP_SEED} with the MCP Server page's edits"
fi

log "Setup complete. No Git repository was initialized and no commit was created."
