data "coder_workspace" "me" {}

data "coder_workspace_owner" "me" {}

locals {
  # Exact pins, bumped by template release. Built by coder-images
  # (github.com/chrisbalmer/coder-images).
  images = {
    base   = "${var.image_registry}/coder-images-base:2.3.0"
    cortex = "${var.image_registry}/coder-images-cortex:2.3.0"
    infra  = "${var.image_registry}/coder-images-infra:2.3.0"
    golang = "${var.image_registry}/coder-images-golang:2.4.0"
    app    = "${var.image_registry}/coder-images-app:2.3.0"
    cad    = "${var.image_registry}/coder-images-cad:2.0.0"
  }

  start = data.coder_workspace.me.start_count
  cad   = data.coder_parameter.image.value == "cad"

  home_path      = "/home/coder"
  repo           = data.coder_parameter.repo.value
  repo_parts     = split("/", trimsuffix(local.repo, "/"))
  repo_folder    = local.repo != "" ? trimsuffix(element(local.repo_parts, length(local.repo_parts) - 1), ".git") : "workspace"
  workspace_path = "${local.home_path}/${local.repo_folder}"

  # null leaves storageClassName unset, so the cluster's default class applies.
  storage_class = (
    var.storage_class != "" ? var.storage_class :
    length(var.storage_class_options) > 0 ? data.coder_parameter.storage_class[0].value :
    null
  )

  labels = {
    "app.kubernetes.io/part-of" = "coder"
    "com.coder.resource"        = "true"
    "com.coder.workspace.id"    = data.coder_workspace.me.id
    "com.coder.workspace.name"  = data.coder_workspace.me.name
    "com.coder.user.id"         = data.coder_workspace_owner.me.id
    "com.coder.user.username"   = data.coder_workspace_owner.me.name
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  # No dir: it's deprecated, and anything but $HOME breaks Coder Desktop file
  # sync. The modules below open the repo folder themselves. The agent's own
  # CODER_AGENT_EXP_* settings are in the pod's env (workspace.tf), because
  # the agent reads them from its process environment; env here only reaches
  # the sessions and scripts it starts.

  # The home PVC hides anything the image put under /home/coder, so nothing
  # here may assume a seeded home. Shell config comes from dotfiles or /etc.
  startup_script = <<-EOT
    set -e
    # fsGroup leaves the PVC root owned by root; give it to the user.
    sudo chown coder:coder ${local.home_path}
    mkdir -p ${local.workspace_path} ~/.config/lab
    install -d -m 700 ~/.ssh

    # Lab connection strings live in ~/.config/lab/env (written by the labs
    # script); make every login shell load them.
    printf '%s\n' '[ -f "$HOME/.config/lab/env" ] && { set -a; . "$HOME/.config/lab/env"; set +a; }' \
      | sudo tee /etc/profile.d/coder-lab-env.sh >/dev/null
  EOT

  metadata {
    display_name = "CPU Usage"
    key          = "0_cpu_usage"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "RAM Usage"
    key          = "1_ram_usage"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Home Disk"
    key          = "3_home_disk"
    script       = "coder stat disk --path ${local.home_path}"
    interval     = 60
    timeout      = 1
  }

  metadata {
    display_name = "CPU Usage (Host)"
    key          = "4_cpu_usage_host"
    script       = "coder stat cpu --host"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Memory Usage (Host)"
    key          = "5_mem_usage_host"
    script       = "coder stat mem --host"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Load Average (Host)"
    key          = "6_load_host"
    # load average scaled by number of cores
    script   = <<-EOT
      echo "`cat /proc/loadavg | awk '{ print $1 }'` `nproc`" | awk '{ printf "%0.2f", $1/$2 }'
    EOT
    interval = 60
    timeout  = 1
  }
}

# Git identity comes from the user's own git config (dotfiles), so it's the same on every
# machine. The registry git-config module set GIT_AUTHOR_*/GIT_COMMITTER_* env vars, which
# override every config file, so dotfiles could never win. Instead this writes a fallback
# identity to the system config (/etc/gitconfig), the lowest-precedence level: anything in
# ~/.config/git/config, ~/.gitconfig or a repo's .git/config overrides it. It lives on the
# container filesystem, so it's rebuilt on every start and never touches the home volume.
resource "coder_script" "git_identity" {
  count              = local.start
  agent_id           = coder_agent.main.id
  display_name       = "Git identity fallback"
  icon               = "/icon/git.svg"
  run_on_start       = true
  start_blocks_login = false
  script             = <<-EOT
    #!/usr/bin/env bash
    set -eu
    # Single-quoted for the shell, so a name or email is never expanded or HTML-escaped.
    sudo git config --system user.name '${replace(coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name), "'", "'\\''")}'
    sudo git config --system user.email '${replace(data.coder_workspace_owner.me.email, "'", "'\\''")}'
    echo "fallback identity: $(git config --system user.name) <$(git config --system user.email)>"
    echo "effective identity: $(git config user.name) <$(git config user.email)> (from $(git config --show-origin user.email | cut -f1))"
  EOT
}

module "git-clone" {
  count    = local.repo != "" ? local.start : 0
  source   = "registry.coder.com/coder/git-clone/coder"
  version  = "2.0.5"
  agent_id = coder_agent.main.id
  url      = local.repo
  base_dir = local.home_path
}

module "dotfiles" {
  count                = local.start
  source               = "registry.coder.com/coder/dotfiles/coder"
  version              = "1.4.2"
  agent_id             = coder_agent.main.id
  default_dotfiles_uri = replace(var.default_dotfiles_uri, "{username}", data.coder_workspace_owner.me.name)
}

# Off by default: the token is a full-scope API key for the owner, readable by
# every process in the workspace. Coder makes one on every start either way;
# this only puts it in the environment.
module "coder-login" {
  count    = data.coder_parameter.coder_login.value == "true" ? local.start : 0
  source   = "registry.coder.com/coder/coder-login/coder"
  version  = "1.1.1"
  agent_id = coder_agent.main.id
}

locals {
  # The SolidCraft MCP server, headless, allowed the repo folder besides its own
  # recovery and temp folders. Claude Code and OpenCode both get it on cad.
  solidcraft_mcp_command = ["solidcraft-cli", "mcp", "--headless", "--compact", "--allow-path", local.workspace_path]

  solidcraft_mcp_reset = <<-EOT
    #!/usr/bin/env bash
    set -euo pipefail
    f="$HOME/.claude.json"
    if [ -f "$f" ] && jq -e '.mcpServers.solidcraft' "$f" > /dev/null; then
      jq 'del(.mcpServers.solidcraft)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    fi
  EOT
}

module "claude-code" {
  count    = local.start
  source   = "registry.coder.com/coder/claude-code/coder"
  version  = "5.5.1"
  agent_id = coder_agent.main.id
  workdir  = local.workspace_path

  # The cad image's SolidCraft MCP server, at Claude Code's user scope
  # (~/.claude.json). Other images don't have solidcraft-cli, so they get
  # nothing.
  mcp = local.cad ? jsonencode({
    mcpServers = {
      solidcraft = {
        command = local.solidcraft_mcp_command[0]
        args    = slice(local.solidcraft_mcp_command, 1, length(local.solidcraft_mcp_command))
      }
    }
  }) : ""
  # ~/.claude.json is on the home volume and the module only adds servers, so
  # an entry from an earlier start would keep its old arguments. Drop it first;
  # the module's install step adds the current one back.
  pre_install_script = local.cad ? local.solidcraft_mcp_reset : null
}

# Skills from the git repositories in agent_content_sources, for every coding
# agent: copied to ~/.agents/skills, and registered with Claude Code as plugin
# marketplaces in its managed settings. modules/ is the repo-root modules/
# directory, copied in by scripts/vendor-modules.sh before init and push.
module "agent_content" {
  count    = local.start
  source   = "./modules/agent-content"
  agent_id = coder_agent.main.id
  sources  = jsondecode(var.agent_content_sources)
}

# herdr, pinned and checksum-verified, with its Claude Code integration so
# agent panes resume after a stop. It waits for Claude Code's install, so the
# integration and a started server find claude. Shared module; see
# modules/herdr.
module "herdr" {
  count            = data.coder_parameter.herdr.value == "true" ? local.start : 0
  source           = "./modules/herdr"
  agent_id         = coder_agent.main.id
  workdir          = local.workspace_path
  wait_for_scripts = flatten(module.claude-code[*].scripts)
  start_server     = data.coder_parameter.herdr_server.value == "true"
}

# OpenCode on cad, with the SolidCraft MCP server, so an agent can model
# without a Claude Code login: opencode_config gives it a provider (an LLM
# gateway) and a model. The module rewrites the global opencode.json from
# opencode_config on every start, then adds the MCP server, so neither goes
# stale. In `opencode run`, pass --auto: nothing else answers its permission
# prompts.
module "opencode" {
  count                = local.cad ? local.start : 0
  source               = "registry.coder.com/coder-labs/opencode/coder"
  version              = "1.0.1"
  agent_id             = coder_agent.main.id
  workdir              = local.workspace_path
  opencode_version     = "2.5.1"
  base_opencode_config = var.opencode_config
  # codemode = false: SolidCraft's tools are offered as direct tool calls,
  # not through OpenCode's execute tool, where the model writes JavaScript
  # that calls them. A small local model did worse through that extra layer.
  mcp = jsonencode({
    solidcraft = {
      type     = "local"
      command  = local.solidcraft_mcp_command
      codemode = false
    }
  })
}

# OpenCode reaches models through coderd's AI Gateway, which authenticates
# with the owner's Coder API token, so each request is attributed to them and
# logged (aibridge_* tables, Loki). opencode_config reads it with
# {env:CODER_AI_GATEWAY_TOKEN}. This is the same full-scope session token the
# coder_login parameter exposes, readable by every process in the workspace;
# it is given only to cad, where OpenCode needs it. Coder rotates it on every
# start.
resource "coder_env" "ai_gateway_token" {
  count    = local.cad ? local.start : 0
  agent_id = coder_agent.main.id
  name     = "CODER_AI_GATEWAY_TOKEN"
  value    = data.coder_workspace_owner.me.session_token
}

# SolidCraft's agent guides (solidcraft-modeling, -editing, -checking and the
# rest) are built into solidcraft-cli, not shipped as skill folders, so no
# agent's skill tool could load them. Write them out on every start, for this
# image's own build, to ~/.agents/skills (OpenCode, Codex, Coder Agents) and
# ~/.claude/skills (Claude Code). agent_content only touches the entries it
# installed itself, so it leaves these alone.
resource "coder_script" "solidcraft_skills" {
  count              = local.cad ? local.start : 0
  agent_id           = coder_agent.main.id
  display_name       = "SolidCraft skills"
  icon               = "/emojis/1f4d0.png"
  run_on_start       = true
  start_blocks_login = false
  script             = <<-EOT
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    # Each guide is a line "solidcraft-<name>", then "  files: A, B, ..." a line later.
    solidcraft-cli skill | awk '/^solidcraft-/ {name = $1} /^  files: / {sub(/^  files: /, ""); gsub(/, /, " "); print name, $0}' |
      while read -r name files; do
        for f in $files; do
          mkdir -p "$tmp/$name/$(dirname "$f")"
          solidcraft-cli skill "$name" "$f" > "$tmp/$name/$f"
        done
      done
    [ -f "$tmp/solidcraft-modeling/SKILL.md" ] || { echo "solidcraft-cli skill listed no guides" >&2; exit 1; }
    for dir in "$HOME/.agents/skills" "$HOME/.claude/skills"; do
      mkdir -p "$dir"
      rm -rf "$dir"/solidcraft-*
      cp -R "$tmp"/. "$dir"/
    done
    echo "Installed: $(cd "$tmp" && echo solidcraft-*)"
  EOT
}

resource "coder_app" "opencode" {
  count        = local.cad ? local.start : 0
  agent_id     = coder_agent.main.id
  slug         = "opencode"
  display_name = "OpenCode"
  icon         = "/icon/opencode.svg"
  open_in      = "slim-window"
  command      = <<-EOT
    #!/usr/bin/env bash
    set -e
    cd "${local.workspace_path}"
    exec opencode --continue
  EOT
}

module "vscode-web" {
  count          = local.start
  source         = "registry.coder.com/coder/vscode-web/coder"
  version        = "1.6.2"
  agent_id       = coder_agent.main.id
  accept_license = true
  folder         = local.workspace_path
}
