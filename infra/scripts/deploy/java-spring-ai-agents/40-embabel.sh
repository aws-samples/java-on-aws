#!/usr/bin/env bash
# 40-embabel.sh: runs the "Further Learning: Embabel" pages (content/embabel/) on the workshop
# IDE the way a participant does, and hard-fails when a page's command does not give the
# output the page describes.
#
# Each page's code blocks are kept verbatim in page_block below and applied as the page says:
# the start.spring.io command runs as is (with ~/environment replaced by ENVIRONMENT_DIR),
# "Create"/"Replace" blocks become the named file, "Add"/"Append"/"Update" blocks are inserted
# where the page puts them, and the Embabel shell starts with the page's `./mvnw spring-boot:run`
# and gets the page's commands on stdin.
#
# Usage:
#   40-embabel.sh [--force] [--brave-url URL]
#   40-embabel.sh --check-content [CONTENT_DIR]
#
#   --force          replace an existing ENVIRONMENT_DIR/prepper (without it the script stops)
#   --brave-url URL  Streamable HTTP URL of the Brave Search MCP server for the "Agent with Web
#                    Search" page (default: BRAVE_MCP_URL). Without a URL that page is skipped.
#   --check-content  compares page_block with the code blocks of CONTENT_DIR/embabel/*/index.en.md
#                    (default: the java-spring-ai-agents repository next to java-on-aws) and
#                    exits non-zero on any difference. Needs no AWS access.
#
# Side effects: creates ENVIRONMENT_DIR/prepper (and deletes it first with --force), downloads
# the project from start.spring.io and its Maven dependencies, calls Amazon Bedrock (Nova Pro and
# Nova Lite through the us. inference profiles, Titan Text Embeddings v2) and, with a Brave URL,
# the Brave MCP server. Writes the shell transcripts to SUITE_LOG_DIR/embabel-*.log. Creates no
# AWS resources and writes no suite state.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

PAGES=(setup domain-models agent-basic agent-brave)
PREP_ANSWERS=("Spring AI" "Learn" "Josh Long, Spring Developer Advocate" "done")
CHAT_QUESTION="What is 1234 + 4321? Reply with the number only."
PROMPT_TIMEOUT_S="${EMBABEL_PROMPT_TIMEOUT_S:-900}"
STARTUP_TIMEOUT_S="${EMBABEL_STARTUP_TIMEOUT_S:-600}"
PREPPER_DIR="${ENVIRONMENT_DIR}/prepper"

# BEGIN PAGE BLOCKS (verbatim copies of the pages' :::code blocks; --check-content compares them)
page_block() {   # page_block PAGE N: prints code block N of content/embabel/PAGE/index.en.md, verbatim
  case "$1:$2" in
    setup:1) cat <<'BLOCK'
cd ~/environment/
curl https://start.spring.io/starter.zip \
-d type=maven-project \
-d language=java \
-d packaging=jar \
-d javaVersion=25 \
-d bootVersion=4.1.3 \
-d baseDir=prepper \
-d groupId=com.embabel \
-d artifactId=prepper \
-d name=prepper \
-d description='Embabel Meeting Prepper Agent' \
-d dependencies=data-jdbc,h2 \
-o prepper.zip

unzip prepper.zip
rm prepper.zip
BLOCK
      ;;
    setup:2) cat <<'BLOCK'
<properties>
    <java.version>25</java.version>
    <embabel-agent.version>1.5.5</embabel-agent.version>
</properties>
BLOCK
      ;;
    setup:3) cat <<'BLOCK'
        <dependency>
            <groupId>com.embabel.agent</groupId>
            <artifactId>embabel-agent-starter</artifactId>
            <version>${embabel-agent.version}</version>
        </dependency>

		<dependency>
			<groupId>com.embabel.agent</groupId>
			<artifactId>embabel-agent-starter-bedrock</artifactId>
			<version>${embabel-agent.version}</version>
		</dependency>

		<dependency>
			<groupId>com.embabel.agent</groupId>
			<artifactId>embabel-agent-starter-shell</artifactId>
			<version>${embabel-agent.version}</version>
		</dependency>

		<dependency>
			<groupId>org.springframework.boot</groupId>
			<artifactId>spring-boot-starter-jackson</artifactId>
		</dependency>
BLOCK
      ;;
    setup:4) cat <<'BLOCK'
spring.ai.bedrock.titan.embedding.input-type=text

embabel.models.default-llm=us.amazon.nova-pro-v1:0
embabel.models.llms.best=us.amazon.nova-pro-v1:0
embabel.models.llms.balanced=us.amazon.nova-lite-v1:0
embabel.models.default-embedding-model=amazon.titan-embed-text-v2:0
BLOCK
      ;;
    setup:5) cat <<'BLOCK'
models:
  - name: "us_amazon_nova_lite_1"
    model_id: "us.amazon.nova-lite-v1:0"
    display_name: "Nova Lite (US)"
    region: "us"
    knowledge_cutoff_date: "2024-05-23"
    pricing_model:
      usd_per1m_input_tokens: 0.06
      usd_per1m_output_tokens: 0.24

  - name: "us_nova_pro_1"
    model_id: "us.amazon.nova-pro-v1:0"
    display_name: "Nova Pro (US)"
    region: "us"
    knowledge_cutoff_date: "2024-05-23"
    pricing_model:
      usd_per1m_input_tokens: 0.8
      usd_per1m_output_tokens: 3.2

embedding_models:
  - name: "titan_embed_text_v2"
    model_id: "amazon.titan-embed-text-v2:0"
    display_name: "Titan Embed Text V2"
    model_type: "titan"
BLOCK
      ;;
    setup:6) cat <<'BLOCK'
package com.embabel.prepper;

import com.embabel.agent.config.models.bedrock.BedrockModelLoader;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.io.DefaultResourceLoader;

@SpringBootApplication
public class PrepperApplication {

	public static void main(String[] args) {
		SpringApplication.run(PrepperApplication.class, args);
	}

}

@Configuration
class AdditionalBedrockModels {

	@Bean
	BedrockModelLoader bedrockModels() {
		return new BedrockModelLoader(new DefaultResourceLoader(), "classpath:models/additional-bedrock.yaml");
	}

}
BLOCK
      ;;
    setup:7) cat <<'BLOCK'
package com.embabel.prepper.shell;

import com.embabel.agent.core.AgentPlatform;
import org.springframework.stereotype.Component;

@Component
record PrepperShell(AgentPlatform agentPlatform) {

}
BLOCK
      ;;
    setup:8) cat <<'BLOCK'
./mvnw spring-boot:run
BLOCK
      ;;
    setup:9) cat <<'BLOCK'
models
BLOCK
      ;;
    setup:10) cat <<'BLOCK'
chat
BLOCK
      ;;
    domain-models:1) cat <<'BLOCK'
package com.embabel.prepper.agent;

import com.embabel.common.ai.prompt.PromptContributor;
import com.fasterxml.jackson.annotation.JsonPropertyDescription;
import org.jetbrains.annotations.NotNull;
import org.springframework.data.annotation.CreatedDate;
import org.springframework.data.annotation.Id;
import org.springframework.data.annotation.LastModifiedDate;
import org.springframework.data.relational.core.mapping.Column;
import org.springframework.data.relational.core.mapping.Table;
import org.springframework.lang.NonNull;
import org.springframework.lang.Nullable;

import java.time.LocalDateTime;
import java.util.List;

public abstract class Domain {

	public record Meeting(String context, String objective,
			@JsonPropertyDescription("A list of participant email addresses or however else we identify them,"
					+ " e.g. 'Roger Daltrey The Who' or 'roger@who.com'") List<String> participants)
			implements
				PromptContributor {
		@NonNull
		@Override
		public String contribution() {
			return "Meeting:\nContext: %s\nObjective: %s\n".formatted(context, objective);
		}
	}

	public record NewContact(String name, @Nullable String email, String writeup) {
	}

	@Table("contact")
	public record Contact(@Id Long id, @Column("name") String name, @Column("email") String email,
			@Column("writeup") String writeup, @CreatedDate @Column("created_at") LocalDateTime createdAt,
			@LastModifiedDate @Column("updated_at") LocalDateTime updatedAt) implements PromptContributor {

		public Contact(NewContact newContact) {
			this(null, newContact.name(), newContact.email(), newContact.writeup(), null, null);
		}

		@NotNull
		@Override
		public String contribution() {
			return "- %s: %s".formatted(email, writeup);
		}

		@NotNull
		@Override
		public String toString() {
			return "Contact{id=%d, name='%s', email='%s', writeup:\n%s}".formatted(id, name, email, writeup);
		}
	}

	public record Participants(List<Contact> participants) implements PromptContributor {

		@NotNull
		@Override
		public String contribution() {
			return "Participants:\n" + participants.stream()
				.map(Contact::contribution)
				.collect(java.util.stream.Collectors.joining("\n"));
		}
	}

	public record IndustryAnalysis(String analysis) {
	}

	public record MeetingStrategy(
			@JsonPropertyDescription("Complete report with a list of key talking points and strategic questions"
					+ " to ask, to help achieve the meeting's objective") String strategy) {
	}

	public record Briefing(Meeting meeting, Participants participants, IndustryAnalysis industryAnalysis,
			MeetingStrategy meetingStrategy, String briefing) {
	}

}
BLOCK
      ;;
    domain-models:2) cat <<'BLOCK'
package com.embabel.prepper.agent;

import org.springframework.data.repository.ListCrudRepository;

interface ContactRepository extends ListCrudRepository<Domain.Contact, Long> {

}
BLOCK
      ;;
    domain-models:3) cat <<'BLOCK'
CREATE TABLE IF NOT EXISTS "contact" (
   "ID" BIGINT AUTO_INCREMENT PRIMARY KEY,
   "name" VARCHAR(255) NOT NULL,
   "email" VARCHAR(255),
   "writeup" TEXT,
   "created_at" TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
   "updated_at" TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
BLOCK
      ;;
    domain-models:4) cat <<'BLOCK'
package com.embabel.prepper.agent;

import com.embabel.agent.api.common.OperationContext;
import com.embabel.common.ai.model.SpringAiEmbeddingService;
import org.springframework.ai.vectorstore.SimpleVectorStore;
import org.springframework.ai.vectorstore.VectorStore;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration
class VectorService {

	@Bean
	VectorStore vectorStore(OperationContext embabel) {
		return SimpleVectorStore.builder(((SpringAiEmbeddingService) embabel.ai().withDefaultEmbeddingService()).getModel())
			.build();
	}

}
BLOCK
      ;;
    domain-models:5) cat <<'BLOCK'
package com.embabel.prepper.agent;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.ai.document.Document;
import org.springframework.ai.vectorstore.VectorStore;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;
import java.util.Map;
import java.util.Optional;

@Service
public class ContactService {

	private final Logger logger = LoggerFactory.getLogger(ContactService.class);

	private final ContactRepository repository;

	private final VectorStore vectorStore;

	public ContactService(ContactRepository repository, VectorStore vectorStore) {
		this.repository = repository;
		this.vectorStore = vectorStore;
	}

	@Transactional(readOnly = true)
	public Optional<Domain.Contact> resolveContact(String identification) {
		var found = vectorStore.similaritySearch(identification)
			.stream()
			.findFirst()
			.flatMap(document -> repository.findById((Long) document.getMetadata().get("id")));
		logger.info("Resolved contact for {}: {}", identification, found);
		return found;
	}

	@Transactional(readOnly = true)
	public List<Domain.Contact> findAll() {
		return repository.findAll();
	}

	@Transactional
	public Domain.Contact createContact(Domain.NewContact newContact) {
		var saved = repository.save(new Domain.Contact(newContact));
		logger.info("Created new contact: {}", saved);
		var contactDocument = new Document("%s <%s>".formatted(saved.name(), saved.email()), Map.of("id", saved.id()));
		vectorStore.add(List.of(contactDocument));
		return saved;
	}

}
BLOCK
      ;;
    domain-models:6) cat <<'BLOCK'
package com.embabel.prepper.shell;

import com.embabel.agent.core.AgentPlatform;
import com.embabel.prepper.agent.ContactService;
import com.embabel.prepper.agent.Domain;
import org.springframework.shell.core.command.annotation.Command;
import org.springframework.stereotype.Component;

import java.util.Optional;
import java.util.Scanner;

@Component
record PrepperShell(AgentPlatform agentPlatform, ContactService contactService) {

    @Command(description = "contacts")
    String contacts() {
        var contacts = contactService.findAll();
        var sb = new StringBuilder();

        sb.append("\n=== CONTACTS LIST ===\n");
        contacts.forEach(contact -> {
            sb.append("\n")
                    .append(contact.name())
                    .append("\n")
                    .append(contact.email())
                    .append("\n")
                    .append(contact.writeup())
                    .append("\n")
                    .append("\n")
                    .append("---")
                    .append("\n");
        });
        sb.append("=====================\n");

        return sb.toString();
    }

    @Command(description = "findcontact")
    Optional<Domain.Contact> findContact() {
        var scanner = new Scanner(System.in);
        System.out.println("Contacts query: ");
        var identification = scanner.nextLine();
        return contactService.resolveContact(identification);
    }

}
BLOCK
      ;;
    domain-models:7) cat <<'BLOCK'
spring.sql.init.mode=always
BLOCK
      ;;
    agent-basic:1) cat <<'BLOCK'
package com.embabel.prepper.agent;

import com.embabel.agent.api.common.Actor;
import com.embabel.agent.prompt.persona.RoleGoalBackstory;
import jakarta.validation.constraints.NotNull;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;
import org.springframework.validation.annotation.Validated;

@Validated
@ConfigurationProperties(prefix = "prepper")
public record PrepperConfig(@NotNull Actor<RoleGoalBackstory> researcher,
    @NotNull Actor<RoleGoalBackstory> industryAnalyzer, @NotNull Actor<RoleGoalBackstory> meetingStrategist,
    @NotNull Actor<RoleGoalBackstory> briefingWriter, @DefaultValue("8") int maxConcurrency) {
}
BLOCK
      ;;
    agent-basic:2) cat <<'BLOCK'
import com.embabel.prepper.agent.PrepperConfig;
import org.springframework.boot.context.properties.EnableConfigurationProperties;

@EnableConfigurationProperties(PrepperConfig.class)
BLOCK
      ;;
    agent-basic:3) cat <<'BLOCK'
prepper.researcher.llm.role=best
prepper.researcher.persona.role=Research Specialist
prepper.researcher.persona.goal=Conduct thorough research on people and companies involved in the meeting. Use web tools to perform your research
prepper.researcher.persona.backstory=As a Research Specialist, your mission is to uncover detailed information about the individuals and entities participating in the meeting. Your insights will lay the groundwork for strategic meeting preparation.

prepper.industry-analyzer.llm.role=balanced
prepper.industry-analyzer.persona.role=Industry Analyst
prepper.industry-analyzer.persona.goal=Analyze the current industry trends, challenges, and opportunities relevant to the meeting's context. Consider market reports, recent developments, and expert opinions to provide a comprehensive overview of the industry landscape. Identify major trends, potential challenges, and strategic opportunities.
prepper.industry-analyzer.persona.backstory=As an Industry Analyst, your analysis will identify key trends, challenges facing the industry, and potential opportunities that could be leveraged during the meeting for strategic advantage

prepper.meeting-strategist.llm.role=best
prepper.meeting-strategist.persona.role=Meeting Strategy Advisor
prepper.meeting-strategist.persona.goal=Develop strategic talking points, questions, and discussion angles for the meeting based on the research and industry analysis conducted
prepper.meeting-strategist.persona.backstory=As a Strategy Advisor, your expertise will guide the development of talking points, insightful questions, and strategic angles to ensure the meeting's objectives are achieved

prepper.briefing-writer.llm.role=best
prepper.briefing-writer.persona.role=Briefing Coordinator
prepper.briefing-writer.persona.goal=Compile all gathered information into a concise, informative briefing document
prepper.briefing-writer.persona.backstory=As the Briefing Coordinator, your role is to consolidate the research, analysis, and strategic insights
BLOCK
      ;;
    agent-basic:4) cat <<'BLOCK'
package com.embabel.prepper.agent;

import com.embabel.agent.api.annotation.AchievesGoal;
import com.embabel.agent.api.annotation.Action;
import com.embabel.agent.api.annotation.Agent;
import com.embabel.agent.api.common.Ai;
import com.embabel.agent.api.common.OperationContext;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.List;

@SuppressWarnings("unused")
@Agent(description = "A meeting prepper agent that helps users prepare for meetings ")
class PrepperAgent {

	private final PrepperConfig config;

	private final ContactService contactService;

	private final static Logger logger = LoggerFactory.getLogger(PrepperAgent.class);

	PrepperAgent(PrepperConfig config, ContactService contactService) {
		this.config = config;
		this.contactService = contactService;
		logger.info("Initialized PrepperAgent with config: {}", config);
	}

	@Action
	Domain.Participants researchParticipants(Domain.Meeting meeting, OperationContext embabel) {
		var researcher = config.researcher().promptRunner(embabel).creating(Domain.NewContact.class);
		var contacts = embabel.parallelMap(meeting.participants(), config.maxConcurrency(),
				participant -> contactService.resolveContact(participant).orElseGet(() -> {
					var newContact = researcher.fromPrompt(participant);
					return contactService.createContact(newContact);
				}));
		return new Domain.Participants(contacts);
	}

	@Action
	Domain.IndustryAnalysis analyzeIndustry(Domain.Meeting meeting, Domain.Participants participants, Ai ai) {
		return config.industryAnalyzer()
			.promptRunner(ai)
			.withPromptContributors(List.of(participants, meeting))
			.createObject("create the industry analysis", Domain.IndustryAnalysis.class);
	}

	@Action
	Domain.MeetingStrategy formulateMeetingStrategy(Domain.Meeting meeting, Domain.Participants participants,
			Domain.IndustryAnalysis industryAnalysis, Ai ai) {
		return config.meetingStrategist()
			.promptRunner(ai)
			.withPromptContributors(List.of(participants, meeting))
			.createObject(industryAnalysis.analysis(), Domain.MeetingStrategy.class);
	}

	@Action
	@AchievesGoal(description = "Produce a briefing for the meeting")
	Domain.Briefing produceBriefing(Domain.Meeting meeting, Domain.Participants participants,
			Domain.IndustryAnalysis industryAnalysis, Domain.MeetingStrategy meetingStrategy, Ai ai) {
		var briefing = config.briefingWriter()
			.promptRunner(ai)
			.withPromptContributors(List.of(participants, meeting))
			.generateText(meetingStrategy.strategy());
		return new Domain.Briefing(meeting, participants, industryAnalysis, meetingStrategy, briefing);
	}

}
BLOCK
      ;;
    agent-basic:5) cat <<'BLOCK'
import com.embabel.agent.api.invocation.AgentInvocation;
import com.embabel.agent.core.ProcessOptions;
import com.embabel.agent.core.Verbosity;
import java.util.ArrayList;
BLOCK
      ;;
    agent-basic:6) cat <<'BLOCK'
    @Command(description = "prep")
    String prep() {
        var scanner = new Scanner(System.in);

        System.out.println("Embabel Meeting Preparation Assistant");
        System.out.println("============================");

        System.out.print("1. Enter meeting context/title: ");
        var context = scanner.nextLine();

        System.out.print("2. Enter meeting objective: ");
        var objective = scanner.nextLine();

        System.out.println("3. Enter participants (one per line, type 'done' to finish):");
        System.out.println("   Examples: Fred Flintstone, bill@bigcompany.com, John Smith CEO Acme Corp");

        var participants = new ArrayList<String>();
        String participant;
        while (!(participant = scanner.nextLine()).equalsIgnoreCase("done")) {
            if (!participant.trim().isEmpty()) {
                participants.add(participant.trim());
                System.out.printf("   Added: %s%n", participant.trim());
            }
        }

        // Print summary before processing
        System.out.println("\n=== MEETING SUMMARY ===");
        System.out.printf("Context: %s%n", context);
        System.out.printf("Objective: %s%n", objective);
        System.out.println("Participants:");
        for (int i = 0; i < participants.size(); i++) {
            System.out.printf("  %d. %s%n", i + 1, participants.get(i));
        }
        System.out.println("=======================");

        System.out.println("\nGenerating briefing...");

        var meeting = new Domain.Meeting(context, objective, participants);
        var briefing = AgentInvocation.builder(agentPlatform)
                .options(ProcessOptions.DEFAULT.withVerbosity(Verbosity.DEFAULT.showPrompts()))
                .build(Domain.Briefing.class)
                .invoke(meeting);
        return briefing.briefing();
    }
BLOCK
      ;;
    agent-brave:1) cat <<'BLOCK'
prepper.researcher.tool-groups=web
prepper.industry-analyzer.tool-groups=web

spring.ai.mcp.client.streamable-http.connections.brave-search-mcp.url=URL_PROVIDED_BY_YOUR_INSTRUCTOR
BLOCK
      ;;
    agent-brave:2) cat <<'BLOCK'
import com.embabel.agent.core.CoreToolGroups;
import com.embabel.agent.core.ToolGroup;
import com.embabel.agent.core.ToolGroupDescription;
import com.embabel.agent.core.ToolGroupPermission;
import com.embabel.agent.tools.mcp.McpToolGroup;
import com.embabel.agent.tools.mcp.ToolCallContextMcpMetaConverter;
import io.modelcontextprotocol.client.McpSyncClient;
import java.util.List;
import java.util.Set;
BLOCK
      ;;
    agent-brave:3) cat <<'BLOCK'
@Configuration
class McpToolGroupsConfiguration {

	private final List<McpSyncClient> mcpSyncClients;

	public McpToolGroupsConfiguration(List<McpSyncClient> mcpSyncClients) {
		this.mcpSyncClients = mcpSyncClients;
	}

	@Bean
	public ToolGroup mcpWebToolsGroup() {
		return new McpToolGroup(ToolGroupDescription.create("Tools for web search and scraping", CoreToolGroups.WEB),
				"mcp", "web", Set.of(ToolGroupPermission.INTERNET_ACCESS), mcpSyncClients, callback -> true,
				ToolCallContextMcpMetaConverter.noOp());
	}

}
BLOCK
      ;;
    *) return 1 ;;
  esac
}
# END PAGE BLOCKS

# ---------------------------------------------------------------------------------------------
# Page content
# ---------------------------------------------------------------------------------------------

page_block_count() {   # page_block_count PAGE: number of blocks page_block holds for PAGE
  local n=0
  while page_block "$1" $((n + 1)) >/dev/null 2>&1; do n=$((n + 1)); done
  printf '%s\n' "${n}"
}

extract_page_block() {   # extract_page_block FILE N: prints the Nth :::code block of FILE
  awk -v want="$2" '
    /^:::code/ { n++; inside = (n == want); next }
    inside && /^:::[[:space:]]*$/ { exit }
    inside { print }
  ' "$1"
}

check_content() {   # check_content CONTENT_DIR
  local content_dir="$1" page file n count failed=false answer
  [[ -d "${content_dir}/embabel" ]] || die "No embabel pages in ${content_dir}"
  for page in "${PAGES[@]}"; do
    file="${content_dir}/embabel/${page}/index.en.md"
    [[ -r "${file}" ]] || die "Missing page ${file}"
    count=$(grep -c '^:::code' "${file}" || true)
    if [[ "${count}" != "$(page_block_count "${page}")" ]]; then
      warn "${page}: the page has ${count} code blocks, page_block has $(page_block_count "${page}")"
      failed=true
    fi
    for ((n = 1; n <= count; n++)); do
      if ! diff -u <(page_block "${page}" "${n}" 2>/dev/null) <(extract_page_block "${file}" "${n}") \
          --label "page_block ${page} ${n}" --label "${file} block ${n}"; then
        failed=true
      fi
    done
  done
  for answer in "${PREP_ANSWERS[@]}"; do
    grep -Eq "^[[:space:]]*${answer}[[:space:]]*$" "${content_dir}/embabel/agent-basic/index.en.md" || {
      warn "agent-basic: the page no longer gives the answer '${answer}'"; failed=true; }
  done
  grep -Fq './mvnw -q compile' "${content_dir}/embabel/setup/index.en.md" || {
    warn "setup: the page no longer runs ./mvnw -q compile"; failed=true; }
  [[ "${failed}" == false ]] || die "40-embabel.sh is out of step with the pages in ${content_dir}/embabel"
  log "40-embabel.sh matches the pages in ${content_dir}/embabel"
}

# ---------------------------------------------------------------------------------------------
# File edits, the way the pages describe them
# ---------------------------------------------------------------------------------------------

write_block() {   # write_block PAGE N FILE: "Create"/"Replace" FILE with the block
  mkdir -p "$(dirname "$3")"
  page_block "$1" "$2" > "$3"
}

ensure_trailing_newline() {
  [[ ! -s "$1" || -z "$(tail -c 1 "$1")" ]] || printf '\n' >> "$1"
}

append_text() {   # append_text FILE TEXT: "Append"/"Update ... with" TEXT at the end of FILE
  ensure_trailing_newline "$1"
  printf '%s\n' "$2" >> "$1"
}

insert_text() {   # insert_text FILE first|last after|before REGEX TEXT
  local file="$1" which="$2" where="$3" regex="$4" text="$5" line tmp
  if [[ "${which}" == first ]]; then
    line=$(grep -nE -- "${regex}" "${file}" | head -n 1 | cut -d: -f1 || true)
  else
    line=$(grep -nE -- "${regex}" "${file}" | tail -n 1 | cut -d: -f1 || true)
  fi
  [[ -n "${line}" ]] || die "No line matching /${regex}/ in ${file}"
  [[ "${where}" == after ]] || line=$((line - 1))
  tmp=$(mktemp)
  { head -n "${line}" "${file}"; printf '%s\n' "${text}"; tail -n +"$((line + 1))" "${file}"; } > "${tmp}"
  mv "${tmp}" "${file}"
}

add_imports() {   # add_imports FILE TEXT: puts the import lines of TEXT after the last import of FILE
  insert_text "$1" last after '^import ' "$(grep '^import ' <<<"$2")"
}

# ---------------------------------------------------------------------------------------------
# Embabel shell driver: one JVM per page (each page ends with a restart), stdin from a FIFO
# kept open between commands. A command's output is everything printed until the next
# "embabel>" prompt.
# ---------------------------------------------------------------------------------------------
SHELL_PID="" SHELL_FIFO="" SHELL_LOG="" SHELL_PROMPTS=0 SHELL_OUT=""

prompt_count() { { grep -o 'embabel>' "${SHELL_LOG}" 2>/dev/null || true; } | wc -l | tr -d ' '; }

kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null || true); do kill_tree "${child}"; done
  kill "$1" 2>/dev/null || true
}

cleanup_shell() {
  [[ -z "${SHELL_PID}" ]] || kill_tree "${SHELL_PID}"
  [[ -z "${SHELL_FIFO}" ]] || rm -f "${SHELL_FIFO}"
  SHELL_PID="" SHELL_FIFO=""
}

shell_start() {   # shell_start NAME: runs the page's ./mvnw spring-boot:run in PREPPER_DIR
  SHELL_LOG="${SUITE_LOG_DIR}/embabel-$1.log"
  SHELL_FIFO="$(mktemp -u "${TMPDIR:-/tmp}/embabel-$1.XXXXXX")"
  mkfifo "${SHELL_FIFO}"
  : > "${SHELL_LOG}"
  log "Starting the Embabel shell for $1 (transcript: ${SHELL_LOG})"
  (cd "${PREPPER_DIR}" && exec bash -c "$(page_block setup 8)") < "${SHELL_FIFO}" >> "${SHELL_LOG}" 2>&1 &
  SHELL_PID=$!
  exec 7> "${SHELL_FIFO}"
  SHELL_PROMPTS=0
  shell_wait_prompt "${STARTUP_TIMEOUT_S}"
}

shell_wait_prompt() {   # shell_wait_prompt TIMEOUT: waits for one more "embabel>" prompt
  local timeout="$1" waited=0 now
  while :; do
    now=$(prompt_count)
    if ((now > SHELL_PROMPTS)); then SHELL_PROMPTS=${now}; return 0; fi
    kill -0 "${SHELL_PID}" 2>/dev/null || { tail -n 40 "${SHELL_LOG}" >&2; die "The Embabel shell exited early (${SHELL_LOG})"; }
    ((waited < timeout)) || { tail -n 40 "${SHELL_LOG}" >&2; die "No Embabel shell prompt after ${timeout}s (${SHELL_LOG})"; }
    sleep 2; waited=$((waited + 2))
  done
}

shell_run() {   # shell_run TIMEOUT LINE...: sends the lines; the command's output is in SHELL_OUT
  local timeout="$1" start
  shift
  start=$(wc -c < "${SHELL_LOG}")
  printf '%s\n' "$@" >&7
  shell_wait_prompt "${timeout}"
  SHELL_OUT=$(tail -c +"$((start + 1))" "${SHELL_LOG}" | sed -e $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g')
}

shell_stop() {   # sends exit and waits for the shell (and Maven) to end with status 0
  local i
  printf 'exit\n' >&7 || true
  exec 7>&-
  for ((i = 0; i < 60; i++)); do kill -0 "${SHELL_PID}" 2>/dev/null || break; sleep 1; done
  kill -0 "${SHELL_PID}" 2>/dev/null && { cleanup_shell; die "The Embabel shell did not exit on 'exit'"; }
  wait "${SHELL_PID}" || { SHELL_PID=""; cleanup_shell; die "The Embabel shell exited non-zero (${SHELL_LOG})"; }
  SHELL_PID=""
  cleanup_shell
}

expect() {   # expect OUTPUT REGEX DESCRIPTION
  grep -Eq -- "$2" <<<"$1" || { printf '%s\n' "$1" | tail -n 40 >&2; die "Expected $3 (/$2/)"; }
  log "OK: $3"
}

# ---------------------------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------------------------

check_models() {
  shell_run 120 "$(page_block setup 9)"
  expect "${SHELL_OUT}" 'Default LLM: us\.amazon\.nova-pro-v1:0' "models: Nova Pro is the default LLM"
  expect "${SHELL_OUT}" 'name: us\.amazon\.nova-pro-v1:0, provider: Bedrock - Roles: best' "models: Nova Pro has the role best"
  expect "${SHELL_OUT}" 'name: us\.amazon\.nova-lite-v1:0, provider: Bedrock - Roles: balanced' "models: Nova Lite has the role balanced"
  expect "${SHELL_OUT}" 'Default embedding service: amazon\.titan-embed-text-v2:0' "models: Titan Text Embeddings v2 is the default"
}

check_chat() {
  shell_run 300 "$(page_block setup 10)" "${CHAT_QUESTION}" exit
  expect "${SHELL_OUT}" 'Conversation finished' "chat: the session ended on exit"
  expect "$(grep -v '^[0-9][0-9]:[0-9][0-9]:' <<<"${SHELL_OUT}")" '(^|[^0-9])5555([^0-9]|$)' "chat: Nova Pro answered 5555"
}

contacts_list() {   # prints the lines between the contacts header and footer
  sed -n '/=== CONTACTS LIST ===/,/^=====================/p' <<<"${SHELL_OUT}" | sed '1d;$d'
}

check_contacts_empty() {
  shell_run 120 contacts
  expect "${SHELL_OUT}" '=== CONTACTS LIST ===' "contacts: the list is printed"
  [[ -z "$(contacts_list | tr -d '[:space:]')" ]] || die "contacts: expected no contacts yet"
  log "OK: contacts: no contacts yet"
}

check_agents() {
  shell_run 120 agents
  expect "${SHELL_OUT}" 'PrepperAgent' "agents: PrepperAgent is listed"
  expect "${SHELL_OUT}" 'Produce a briefing for the meeting' "agents: the briefing goal is listed"
}

check_prep() {   # check_prep PAGE
  local after
  shell_run "${PROMPT_TIMEOUT_S}" prep "${PREP_ANSWERS[@]}"
  expect "${SHELL_OUT}" "Added: ${PREP_ANSWERS[2]}" "prep: the participant was read"
  expect "${SHELL_OUT}" '=== MEETING SUMMARY ===' "prep: the summary is printed"
  after=$(sed -n '/Generating briefing\.\.\./,$p' <<<"${SHELL_OUT}")
  [[ -n "${after}" ]] || die "prep: the agent did not start"
  if grep -Eq 'Unable to run command|Exception|\] failed|ERROR' <<<"${after}"; then
    printf '%s\n' "${after}" | tail -n 60 >&2
    die "prep: the agent failed ($1, ${SHELL_LOG})"
  fi
  expect "${after}" '\] ([A-Za-z ]+: )?(process )?completed in' "prep: the agent process completed ($1)"
  shell_run 120 contacts
  expect "$(contacts_list)" 'Josh Long' "contacts: the researched contact is stored ($1)"
}

check_tools() {
  shell_run 120 tools
  expect "${SHELL_OUT}" 'role:web, artifact:web, .*provider:mcp' "tools: the web tool group is registered"
  if grep -E 'role:web, artifact:web' <<<"${SHELL_OUT}" | grep -q 'No tools found'; then
    die "tools: the Brave MCP server returned no tools"
  fi
  log "OK: tools: the Brave MCP server has tools"
}

# ---------------------------------------------------------------------------------------------
# Pages
# ---------------------------------------------------------------------------------------------

page_setup() {   # embabel/setup
  local java_dir="${PREPPER_DIR}/src/main/java/com/embabel/prepper" initializr
  log "Page: Project Setup"
  mkdir -p "${ENVIRONMENT_DIR}"
  initializr=$(page_block setup 1)
  (bash -Eeuo pipefail -c "${initializr//\~\/environment/"${ENVIRONMENT_DIR}"}") \
    > "${SUITE_LOG_DIR}/embabel-initializr.log" 2>&1 || {
      tail -n 20 "${SUITE_LOG_DIR}/embabel-initializr.log" >&2
      die "Project generation failed (${SUITE_LOG_DIR}/embabel-initializr.log)"; }
  [[ -f "${PREPPER_DIR}/pom.xml" ]] || die "start.spring.io did not create ${PREPPER_DIR}/pom.xml"
  insert_text "${PREPPER_DIR}/pom.xml" first after '<java.version>' "$(page_block setup 2 | sed -n 3p)"
  insert_text "${PREPPER_DIR}/pom.xml" first after '^[[:space:]]*<dependencies>' "$(page_block setup 3)"
  (cd "${PREPPER_DIR}" && ./mvnw -q compile) > "${SUITE_LOG_DIR}/embabel-mvnw-compile.log" 2>&1 || {
    tail -n 40 "${SUITE_LOG_DIR}/embabel-mvnw-compile.log" >&2; die "./mvnw -q compile failed"; }
  append_text "${PREPPER_DIR}/src/main/resources/application.properties" "$(page_block setup 4)"
  write_block setup 5 "${PREPPER_DIR}/src/main/resources/models/additional-bedrock.yaml"
  write_block setup 6 "${java_dir}/PrepperApplication.java"
  write_block setup 7 "${java_dir}/shell/PrepperShell.java"
  shell_start setup
  check_models
  check_chat
  shell_stop
}

page_domain_models() {   # embabel/domain-models
  local agent_dir="${PREPPER_DIR}/src/main/java/com/embabel/prepper/agent"
  log "Page: Domain Models"
  write_block domain-models 1 "${agent_dir}/Domain.java"
  write_block domain-models 2 "${agent_dir}/ContactRepository.java"
  write_block domain-models 3 "${PREPPER_DIR}/src/main/resources/schema.sql"
  write_block domain-models 4 "${agent_dir}/VectorService.java"
  write_block domain-models 5 "${agent_dir}/ContactService.java"
  write_block domain-models 6 "${PREPPER_DIR}/src/main/java/com/embabel/prepper/shell/PrepperShell.java"
  append_text "${PREPPER_DIR}/src/main/resources/application.properties" "$(page_block domain-models 7)"
  shell_start domain-models
  check_contacts_empty
  shell_stop
}

page_agent_basic() {   # embabel/agent-basic
  local java_dir="${PREPPER_DIR}/src/main/java/com/embabel/prepper" block
  log "Page: Basic Agent"
  write_block agent-basic 1 "${java_dir}/agent/PrepperConfig.java"
  block=$(page_block agent-basic 2)
  add_imports "${java_dir}/PrepperApplication.java" "${block}"
  insert_text "${java_dir}/PrepperApplication.java" first before '^@SpringBootApplication' \
    "$(grep -v -e '^import ' -e '^[[:space:]]*$' <<<"${block}")"
  append_text "${PREPPER_DIR}/src/main/resources/application.properties" "$(page_block agent-basic 3)"
  write_block agent-basic 4 "${java_dir}/agent/PrepperAgent.java"
  add_imports "${java_dir}/shell/PrepperShell.java" "$(page_block agent-basic 5)"
  insert_text "${java_dir}/shell/PrepperShell.java" last before '^}' "$(page_block agent-basic 6)"$'\n'
  shell_start agent-basic
  check_agents
  check_prep agent-basic
  shell_stop
}

page_agent_brave() {   # embabel/agent-brave
  local application="${PREPPER_DIR}/src/main/java/com/embabel/prepper/PrepperApplication.java" properties
  if [[ -z "${BRAVE_MCP_URL}" ]]; then
    warn "Skipping the page 'Agent with Web Search': no --brave-url and no BRAVE_MCP_URL"
    return 0
  fi
  log "Page: Agent with Web Search"
  properties=$(page_block agent-brave 1)
  append_text "${PREPPER_DIR}/src/main/resources/application.properties" \
    "${properties//URL_PROVIDED_BY_YOUR_INSTRUCTOR/"${BRAVE_MCP_URL}"}"
  add_imports "${application}" "$(page_block agent-brave 2)"
  append_text "${application}" $'\n'"$(page_block agent-brave 3)"
  shell_start agent-brave
  check_tools
  check_prep agent-brave
  shell_stop
}

main() {
  local force=false check=false content_dir="${SCRIPT_DIR}/../../../../../java-spring-ai-agents/content"
  BRAVE_MCP_URL="${BRAVE_MCP_URL:-}"
  while (($#)); do
    case "$1" in
      --force) force=true; shift ;;
      --brave-url) [[ $# -ge 2 ]] || die "--brave-url requires a value"; BRAVE_MCP_URL="$2"; shift 2 ;;
      --check-content)
        check=true; shift
        if (($#)) && [[ "$1" != --* ]]; then content_dir="$1"; shift; fi
        ;;
      -h|--help) sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
      *) die "Unknown argument: $1" ;;
    esac
  done
  if [[ "${check}" == true ]]; then check_content "${content_dir}"; return 0; fi
  [[ -z "${BRAVE_MCP_URL}" || "${BRAVE_MCP_URL}" =~ ^https?://[^[:space:]|]+$ ]] || die "Invalid Brave MCP URL"

  print_prerequisites "Java 25, curl, unzip, pgrep, and Bedrock access to Nova Pro, Nova Lite (us. profiles) and Titan Text Embeddings v2"
  init_context_read_only
  require_cmd java; require_cmd curl; require_cmd unzip; require_cmd pgrep
  [[ "${AWS_REGION}" == us-* ]] || die "The pages use the us. inference profiles; ${AWS_REGION} is not a US Region"
  if [[ -e "${PREPPER_DIR}" ]]; then
    [[ "${force}" == true ]] || die "${PREPPER_DIR} exists; rerun with --force to replace it"
    rm -rf "${PREPPER_DIR}"
  fi
  trap cleanup_shell EXIT
  page_setup
  page_domain_models
  page_agent_basic
  page_agent_brave
  log "Embabel pages passed"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
