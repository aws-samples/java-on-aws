# Idempotent deployment suite

This suite deploys and verifies the Unicorn Rentals Spring AI workshop. It builds and tests the code a participant builds from the workshop pages, so a passing suite means the pages work. The manual-workshop `cleanup.sh` entry point stays separate.

## Order and targets

Run the complete flow for all deployment targets:

```bash
./00-deploy-all.sh
```

To deploy and test one target only:

```bash
./00-deploy-all.sh --target eks|ecs|lambda|agentcore
```

`--target all` is equivalent to omitting `--target`. The orchestrator runs `01`–`05`, every selected script from `10`–`13`, `20`, and `30` once for each deployed target. Cleanup is never automatic. Every stage can also run independently and prints its prerequisites.

The EKS, ECS, Lambda, and AgentCore scripts are separate deployment targets. Re-running a stage discovers deterministic resource names and creates or updates the desired configuration. State is stored in `~/environment/.java-spring-ai-agents-suite.env`, is bound to one AWS account and Region, and contains no passwords, tokens, or database credentials.

Workshop resource names match the workshop content:

- ECR repositories: `aiagent` and `mcpserver`
- ECR image tags: `aiagent:latest` for EKS and ECS, `aiagent:agentcore` for AgentCore Runtime
- AgentCore Runtime: `aiagent`
- Kubernetes namespaces and services: `aiagent` and `mcpserver`

## Source trees

`01-setup.sh` prepares the two source trees a participant has after the build pages (Create the AI Agent through Security):

- `~/environment/aiagent` is a copy of `apps/aiagent`. That directory holds exactly the agent the pages produce: the Spring Initializr project (Spring Boot 4.2.0, Spring AI 2.1.0, Java 25) with the pages' `pom.xml`, `application.properties`, classes, and the Web UI files. It uses Claude Sonnet 5.5 (`global.anthropic.claude-sonnet-5-5`) without `temperature`, Titan Text Embeddings V2, JDBC chat memory and PgVector on the workshop Aurora database, the MCP client, and Cognito JWT security with `/load` limited to the `admin` user.
- `~/environment/mcpserver` is `apps/unicorn-store-spring` with the MCP Server page's commands applied as written (`yq` on `application.yaml`, GNU `sed` on `pom.xml` with Spring AI BOM 2.1.0, and `UnicornTools.java`).

When a page changes the agent, change `apps/aiagent` to the same final state. Deployment stages make the edits their own page makes: `10` and `11` add the Jib plugin with the EKS and ECS pages' `sed` (`add_jib_plugin` in `_suite-lib.sh`), and `13` copies `~/environment/aiagent` to `~/environment/aiagent-agentcore` and adds the spring-ai-agentcore 2.4.1 BOM and Runtime starter there, as the AgentCore page does.

`10`, `11` and `13` need GNU `sed` (the workshop IDE has it); `13` also needs `docker buildx` for the arm64 image.

Existing source trees are kept. `01-setup.sh --force` replaces both trees. `05-security.sh` writes the Cognito IDs into `static/config.json` as the Security page does; `05-security.sh --rotate-passwords` is the only mode that changes passwords for existing workshop users.

## Test scope

`30-test.sh --target TARGET` obtains Cognito tokens for `alice` and `admin` and hard-fails on:

- health (`/actuator/health`, or the AgentCore Runtime status)
- authentication: unauthenticated `/invocations` and `/load` return 401 or 403, and `/load` as `alice` returns 403
- persona, and conversation memory across two turns
- PgVector RAG: when its marker document is not retrievable yet, the test loads it through `/load` as `admin`, as the Knowledge and Security pages do. AgentCore Runtime has no `/load`, so for that target the test uses the recorded EKS, ECS, or Lambda endpoint, which share the vector store.
- the date/time tool, the weather tool (the reply must contain the tool's `Min:`/`Max:` output from Open-Meteo), and the MCP Unicorn inventory

## Embabel

`40-embabel.sh [--force] [--brave-url URL]` runs the optional "Further Learning: Embabel" pages on the IDE (Embabel 1.5.5, Spring Boot 4.1.3, Nova Pro/Lite and Titan in a US Region). It builds `~/environment/prepper` from the pages' code blocks and hard-fails on the `models`, `chat`, `contacts`, `agents`, `prep` and `tools` checks. The web-search page runs only with `--brave-url` or `BRAVE_MCP_URL`. `--force` replaces an existing `~/environment/prepper`. `00-deploy-all.sh --embabel` runs it after the tests.

After changing an Embabel page, run `./40-embabel.sh --check-content [CONTENT_DIR]` (no AWS needed) and update the page copies in `page_block` until it passes.

## Cleanup safety

`99-cleanup.sh` is plan-only by default. `99-cleanup.sh --apply` removes only resources tracked by this suite or restores settings recorded before modification. It never deletes the prerequisite CloudFormation stack, VPC, Aurora cluster, EKS cluster, precreated ECS service, IAM roles, workshop bucket, ECR repositories, or participant source directories.

Use `90-diagnose.sh` for read-only status collection before changing or cleaning resources. Participants who followed manual workshop commands use the separate `cleanup.sh` referenced by the workshop cleanup section.

## Live AWS verification

Before workshop use, run the stages in a disposable workshop account and verify EKS Pod Identity and Secrets Store CSI integration, internal MCP ALB reachability, ECS Express updates, Lambda Web Adapter behavior, AgentCore Runtime authorization, CloudFront propagation, and Bedrock model access. `30-test.sh` is the live acceptance gate.
