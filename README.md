# agent-cli

A config-driven CLI for managing per-project **agent git worktrees** with isolated Docker
stacks. Each agent gets its own worktree, branch, and Docker stack (own image, ports, and
services) so you can run many in parallel without collisions. Everything project-specific —
repo location, worktree root, ports, services, env files, lifecycle steps, and the files
rendered into each worktree — is declared in `~/.config/agent-cli/`, so one tool drives any
number of projects.

`bin/agent` is a self-contained Ruby/Thor script that declares its dependencies inline
(`bundler/inline`: `thor`, `colorize`) and is meant to be symlinked onto your `PATH`. It is
not a gem.

## Install

```bash
git clone <this repo> ~/code/agent-cli
~/code/agent-cli/bin/agent install   # seeds ~/.config/agent-cli/ and installs the `agent` binstub
```

`install` also drops an `agent` binstub onto your `PATH`. It defaults to your Homebrew bin
directory and prompts so you can override it (e.g. `~/bin`):

```bash
agent install                 # prompts for the binstub location (default: Homebrew bin)
agent install --bindir ~/bin  # install the binstub to a specific dir
agent install -y              # accept the default location without prompting
```

The binstub is a small wrapper that `exec`s the executable at its real checkout path, so
`lib/` and the rest of the checkout are always found regardless of where the binstub lives.
An existing file not created by agent-cli is never overwritten.

`agent install` creates:

```
~/.config/agent-cli/
  config.yaml          # global + per-project settings
  rails-app/           # empty drop-dir — put this project's templates here
  node-client/         # empty drop-dir
```

It seeds `config.yaml` and an empty directory per configured project. It does **not** create
compose templates — those are stack-specific and you write them yourself (see
[Templates](#templates) below).

Re-running `install` never clobbers existing config/template files (and regenerates only
its own binstub). Then edit `config.yaml` so each project's `repo_path` points at your
checkout.

## Configuration (`~/.config/agent-cli/config.yaml`)

```yaml
worktree_root: ~/code/worktrees      # global default base for all worktrees

projects:
  api:
    repo_path: ~/code/mycompany-api
    worktree_root: mycompany-api-agents # relative -> <global>/mycompany-app-agents; absolute -> as-is
    branch_prefix: "agent/"
    base: main
    image_prefix: mycompany_api_agent_  # image = "#{image_prefix}#{name.tr('-','_')}"
    service: app                     # primary service for `agent run`
    env_files: [.env, .env.test]     # copied repo -> worktree at create
    compose_env_file: null           # --env-file passed to every docker compose call
    variables:                       # each becomes a --<name> flag on create/mount
      rails_port:  { type: numeric, container_port: 3000 }
      microservice_port: { type: numeric }
    wait_for:                        # readiness gate before tasks run (null to skip)
      service: postgres
      command: [pg_isready]
      retries: 30
      interval: 2
    tasks:                           # named tasks; each value is a list of docker compose arg lists
      setup_db:
        - [run, --rm, app, bin/rails, "db:create", "db:schema:load"]
      seed:
        - [run, --rm, app, bin/rails, "db:seed"]
    post_create:                     # tasks to run after the stack is up; skip any with --skip-<name>
      - setup_db
      - seed
```

Each agent worktree ends up at `<resolved worktree_root>/<agent-name>`, e.g.
`~/code/worktrees/mycompany-api-agents/my-feature`.

### Tasks & the create lifecycle

`tasks` is a map of name → an ordered list of `docker compose` argument lists (a task may
run multiple steps). `post_create` lists which task names run, in order, after the stack is
up and `wait_for` passes. Every referenced task gets an auto-generated `--skip-<name>` flag
on `agent create`, so you can opt out of any one of them at create time:

```bash
agent create my-feature --rails_port 3001 --skip-seed   # run setup_db, skip seed
```

(Dashes and underscores are interchangeable in the flag, so `--skip-setup-db` and
`--skip-setup_db` both target the `setup_db` task.)

## Templates

agent-cli does not ship compose overrides — they depend on your Docker stack — so you write
one per project. On `agent create`, agent-cli renders these files from the project's config
dir into the new worktree:

| Template file | Where it goes | Rendered into the worktree as | Required |
| --- | --- | --- | --- |
| `compose.override.yaml.tt` | `~/.config/agent-cli/<project>/` | `compose.override.yaml` | yes |
| `CLAUDE.md.tt` | `~/.config/agent-cli/<project>/` | `CLAUDE.md` | no (warns if absent) |

So for a project named `rails-app`, the compose template lives at
`~/.config/agent-cli/rails-app/compose.override.yaml.tt`.

### How to write one

Templates are **ERB** (the same `.tt` format Thor uses). Inside a template you can reference:

- `name` — the agent name
- `image` — `"<image_prefix><name with hyphens→underscores>"`, e.g. `rails_app_agent_my_feature`
- `project` — the project name
- `repo_path` — the project's repo path
- every variable declared under the project's `variables:` (e.g. `rails_port`, `client_port`,
  `sidecar_port`) — set to its value, or `nil` when not passed

Unknown references render as empty, so templates stay forgiving. Use `<% ... -%>` to trim the
trailing newline of a control line.

A compose override's job is to point the services at this agent's dedicated image and ports.
The standard trick is Docker Compose's `!override` tag, which replaces (rather than merges)
the parent `compose.yaml` value — so the agent stack doesn't fight the main checkout over
ports. A minimal single-service example:

```erb
# Auto-generated by agent — DO NOT EDIT
services:
  app:
    image: <%= image %>
<% if rails_port -%>
    ports: !override
      - "<%= rails_port %>:3000"
<% else -%>
    ports: !override []
<% end -%>
    networks: !override
      - default
networks: !override
  default:
```

Full, working examples for a database-backed Rails stack and a single-service Node stack live
in [`examples/`](examples/) in this repo. Copy one as a starting point:

```bash
cp examples/rails-app/compose.override.yaml.tt ~/.config/agent-cli/rails-app/
cp examples/rails-app/CLAUDE.md.tt             ~/.config/agent-cli/rails-app/
```

Or run `agent onboard <project>` to scaffold a starter template alongside a new config entry.

## Commands

```
agent install                 # seed ~/.config/agent-cli/
agent onboard [PROJECT]        # interactively add a project + scaffold its templates
agent create NAME [--project P] [--<var> N ...] [--branch B] [--base REF] [--skip-<task> ...]
agent list    [--project P]
agent start   [NAME] [--project P]
agent stop    [NAME] [--project P]
agent mount   [NAME] [--project P] [--<var> N ...]   # expose/update ports, re-render override
agent unmount [NAME] [--project P]                   # drop the primary port mapping
agent destroy [NAME] [--project P] [--force]
agent nuke    [--project P]                          # destroy ALL agents for a project
agent run -- COMMAND...                              # run in the current agent's container
```

### Which project a command targets

1. `--project P` if given;
2. else the `project` recorded in a `.agent.json` in the current directory (you're inside a worktree);
3. else the current directory's git repo matched against a configured `repo_path`;
4. else it aborts and suggests `agent onboard`.

Per-project variables (ports) are exposed as real flags. Thor dasherizes them, so
`rails_port` becomes `--rails-port`.

## Per-agent files

Each worktree gets three ephemeral files, all marked `git update-index --skip-worktree` so
they never get committed back:

- `.agent.json` — metadata (`name`, `project`, `branch`, `branch_auto_created`, `variables`, `created_at`)
- `compose.override.yaml` — rendered from the project template
- `CLAUDE.md` — rendered from the project template

## Tests

Pure-Ruby units use stdlib **minitest** (no gems, no Gemfile):

```bash
for f in test/*_test.rb; do ruby "$f"; done
```

These cover config loading and project resolution, worktree path resolution, and exact
rendering of the `compose.override.yaml` templates.
