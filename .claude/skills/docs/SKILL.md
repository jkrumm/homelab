---
name: docs
description: HomeLab documentation maintenance — audit infrastructure changes and update README.md, AGENTS.md, docs/, and skill files
context: main
---

# docs

**When to use:**

- After adding/removing services in docker-compose.yml
- After creating/modifying scripts
- After changing ports, paths, or configurations
- Before committing infrastructure changes
- When detecting new multi-component stacks

**What this skill does:**

1. Scans docker-compose.yml for new/removed services
2. Checks scripts/ directory for new scripts
3. Audits config files and mount points
4. Detects multi-component stacks with `com.centurylinklabs.watchtower.enable: "false"`
5. Updates the single owning doc per fact (README = onboarding/service access, AGENTS.md = operating rules/gotchas, docs/ = runbooks/rationale) — never restates a fact in two places
6. Synchronizes Table of Contents
7. Updates behavior documentation in docs/
8. Prompts to extend /upgrade-stack for new stacks

> **Note:** The dashboard + REST API used to live here under `packages/api`
> and `packages/dashboard`. Both moved to `jkrumm/argo` (runs natively on the Mac mini).
> Hermes skill regeneration (the `argo-api` skill in `~/SourceRoot/hermes-agent`)
> now belongs to argo's docs flow, not this one.

**What this skill does NOT do:**

- Execute infrastructure changes (only documents them)
- Commit changes automatically (use /commit after review)
- Modify scripts or configurations
- Create new services or scripts

---

## Audit Checklist

When running this skill, I will check:

### Infrastructure Changes

- [ ] New/removed services in docker-compose.yml
- [ ] New scripts in `scripts/` or repo root
- [ ] Modified config files in `config/`
- [ ] Changed uptime-kuma/monitors.yaml
- [ ] Storage mount point changes

### Multi-Component Stack Detection

- [ ] Services with `com.centurylinklabs.watchtower.enable: "false"`
- [ ] Group services by prefix (`karakeep*`)
- [ ] Check if stack exists in `.claude/skills/upgrade-stack/SKILL.md`
- [ ] Prompt to add new stacks to /upgrade-stack

**Current stacks in /upgrade-stack:**

- Karakeep sidecars (`karakeep-chrome`, `karakeep-meili`)

Caddy and cloudflared are pinned and bumped by hand, outside /upgrade-stack (`docs/docker-operations.md` -> Container updates).

### Documentation Sync

- [ ] README.md "Service Access" tables and "Infrastructure Overview" service count
- [ ] README.md Table of Contents
- [ ] AGENTS.md "Docker operations" and "Verify & Monitor"
- [ ] `docs/docker-operations.md` make-target table
- [ ] docs/\*.md behavior documentation

---

## Documentation Standards

### Where commands live

Commands live in exactly one place each:

- `docs/docker-operations.md` — the make-target table (source of truth; `make help` is the live list)
- `README.md` — setup steps and service access URLs
- `AGENTS.md` — operating rules, gotchas and the commands that verify production

When a command changes, update the file that owns it and link to it from the others.
Never copy it into a second file.

### Behavior Documentation (docs/\*.md)

Create detailed behavior docs for complex scripts with:

- Multiple failure modes or recovery paths
- Self-healing logic users need to understand
- Configuration affecting system behavior

**Required sections:**

1. Overview - Purpose and design principles
2. Health checks - What the script monitors
3. Failure scenarios - Each failure type with behavior
4. Recovery behaviors - Escalation level actions
5. Manual intervention - When and how
6. Configuration - Key variables and effects

**Naming:** `docs/<script-name>-behaviors.md`

---

## Workflow

### Phase 1: Audit

Scan and identify changes:

```markdown
## Documentation Audit Results

### New Services

- [Service Name] (port X, URL, purpose)
  Type: Public/Private/Internal

### New Scripts

- [Script name] in scripts/
  Purpose: [brief description]

### Modified Configurations

- [Config file]: [what changed]

### Multi-Component Stack Check

✅ Karakeep sidecars: 2 services, already in /upgrade-stack
⚠️ NEW: <stack-name> detected (N services with watchtower opted-out)
→ Prompt: Add <stack-name> to /upgrade-stack?

### Outdated Documentation

- [Command/service] needs update in [file]
```

### Phase 2: Update Documentation

If changes found, update:

**README.md:**

- Infrastructure Overview (service count)
- Service Access tables (Public/Private/Internal/VPS/Tailscale)
- Table of Contents (if structure changed)

**AGENTS.md:**

- Docker operations (rules and gotchas; new make targets also go in the
  `docs/docker-operations.md` table)
- Verify & Monitor (new health URLs or probes)

**docs/\*.md:**

- Update behavior documentation if script logic changed
- Verify timeouts and states match code
- New script: document it in the one file that owns its use — the README.md setup step
  that installs it, the AGENTS.md rule that runs it, or its runbook in `docs/` — plus
  `docs/<script-name>-behaviors.md` when it has failure modes or recovery paths

### Phase 3: Extend /upgrade-stack (if needed)

If new multi-component stack detected:

1. Prompt user: "New stack {name} detected. Add to /upgrade-stack?"
2. If approved, read `.claude/skills/upgrade-stack/SKILL.md`
3. Add new section to "Manually-Managed Containers"
4. Document version sources and compatibility requirements
5. Note in commit message

---

## Files Updated

| File                                                           | What Gets Updated                                                                               |
| -------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `README.md`                                                    | ToC, Service Access tables, Infrastructure Overview                                             |
| `AGENTS.md`                                                    | Operating rules, Docker operations, Verify & Monitor                                            |
| `docs/docker-operations.md`                                    | Make-target table                                                                               |
| `docs/watchdog-behaviors.md`                                   | Failure scenarios, recovery states                                                              |
| `docs/*.md`                                                    | Behavior documentation for modified scripts                                                     |
| `uptime-kuma/monitors.yaml`                                    | If monitor config changed                                                                       |
| `.claude/skills/upgrade-stack/SKILL.md`                        | New multi-component stacks                                                                      |
| `.claude/skills/docs/SKILL.md`                                 | This file - if audit scope changes                                                              |

---

## Validation Checklist

After updates:

- [ ] All docker-compose.yml services documented
- [ ] All scripts in scripts/ have usage docs
- [ ] Port numbers match docker-compose.yml
- [ ] Mount paths match server layout
- [ ] SSH commands use correct host aliases
- [ ] op prefix included where needed
- [ ] Markdown links work (no broken anchors)
- [ ] Table formatting correct
- [ ] Behavior docs match actual script code
- [ ] Multi-component stacks with watchtower opted-out in /upgrade-stack
- [ ] This skill file covers all doc types

---

## Output Format

```markdown
## Documentation Updated

**Files modified:**

- README.md: [specific changes]
- AGENTS.md: [specific changes]
- docs/\*.md: [specific changes]
- .claude/skills/\*.md: [specific changes]

**Services added:**

- [Service name]: [port, URL, purpose]

**Commands added:**

- [Command]: [description]

**Multi-component stacks:**

- [Stack name]: Added to /upgrade-stack

**Next steps:**

- Review changes: `git diff`
- Commit: `/commit`
```

---

## Integration

### With /upgrade-stack

- Detects new stacks with `com.centurylinklabs.watchtower.enable: "false"` labels
- Prompts to add to `.claude/skills/upgrade-stack/SKILL.md`
- Updates "Manually-Managed Containers" section automatically

### With /commit

After documentation updates:

```bash
/commit
```

Creates commit with docs changes.
