# Seed Marco's starter opportunities — run from IEx (merlinex):
#   Code.eval_file("/home/jedi/workbench/flx/memelex/scripts/seed_marco_opportunities.exs")
#
# Creates two flagship opportunity tidbits if they don't already exist:
#   1. Whiteboard MCP (whiteboard-mcp.com) — Luke's own product, marketing push
#   2. Merlinex — investment vs agentic consultancy (dual angle)

alias Memelex.My.Wiki

IO.puts("=== Seeding Marco's Starter Opportunities ===\n")

existing = Wiki.find_all(tagged: "marco_knowledge")
IO.puts("Existing marco_knowledge tidbits: #{length(existing)}")
for t <- existing, do: IO.puts("  - #{t.title} (#{Enum.join(t.tags, ", ")})")
IO.puts("")

find_by_title = fn title ->
  Enum.find(existing, fn t -> t.title == title end)
end

# ── Opportunity 1: Whiteboard MCP ──────────────────────────────────────
whiteboard_title = "Whiteboard MCP — marketing push"
whiteboard_body = """
# Whiteboard MCP

**URL:** https://whiteboard-mcp.com
**Type:** Open source product (Luke's own)
**Category:** Opportunity — marketing / user acquisition
**Status:** Identified (active push)

## What it is

An MCP server that integrates Excalidraw whiteboard with Claude. Lets Claude \
draw diagrams, flowcharts, and visual structures directly into an Excalidraw \
canvas. Sits squarely in the Anthropic MCP ecosystem — a developer-tooling \
play that also showcases what MCP can do.

## Strategic angle

This is a **marketing / reputation** opportunity, not a revenue opportunity. \
The goal isn't to monetize Whiteboard MCP directly — it's to use it as a \
credibility beacon:

- Establish Luke as a known contributor in the MCP / AI tooling space
- Drive traffic to whiteboard-mcp.com and get GitHub stars
- Use adoption as a talking point for the Merlinex investor story
- Build an audience Luke can later pitch Merlinex to
- Open doors to Anthropic's developer ecosystem and community

## Channels to explore

- GitHub stars and README polish
- Anthropic community (Discord, forum, MCP showcase listings)
- Developer-focused social (X/Twitter, Bluesky, Hacker News, Lobsters)
- MCP-curated lists (awesome-mcp repos, directories)
- Blog posts / demo videos showing concrete use cases
- Podcast appearances (MCP, AI tooling, developer productivity)
- Conference talks / meetup lightning talks

## Current state

TODO — Marco to scan current metrics: stars, traffic, known backlinks, \
outstanding issues. Baseline the starting point before planning the push.

## Next actions (for Marco)

1. Research: check current GitHub stars, traffic (if analytics exist), \
   who's linked to whiteboard-mcp.com so far
2. Draft a messaging sheet: one-liner, elevator pitch, target audiences
3. Identify 3-5 high-leverage distribution channels to start with
4. Propose a 2-week launch push plan to Luke for approval
5. Track any inbound interest, GitHub issues, or mentions that come in

## Links

- Product: https://whiteboard-mcp.com
- Related portfolio: Merlinex (same ecosystem play — MCP + AI agents)
"""

case find_by_title.(whiteboard_title) do
  nil ->
    tb = Wiki.new(%{
      title: whiteboard_title,
      data: whiteboard_body,
      tags: ["marco", "marco_knowledge", "opportunity", "whiteboard_mcp"]
    })
    IO.puts("✓ Created: #{tb.title}")
    IO.puts("  uuid: #{tb.uuid}")
    IO.puts("  tags: #{Enum.join(tb.tags, ", ")}")

  existing_tb ->
    IO.puts("• Already exists: #{existing_tb.title}")
    IO.puts("  uuid: #{existing_tb.uuid}")
end

IO.puts("")

# ── Opportunity 2: Merlinex ────────────────────────────────────────────
merlinex_title = "Merlinex — investment or agentic consultancy"
merlinex_body = """
# Merlinex / Fluxus Ecosystem

**Type:** Flagship project (Luke's)
**Category:** Opportunity — dual-angle (investment + consultancy)
**Status:** Identified (exploring both angles)

## What it is

Merlinex is a Scenic-based GUI framework for AI agents, built on the Fluxus \
ecosystem (Elixir). It's the platform hosting the agent fleet (Moneypenny, \
Commodore Finley, Marco, Ephemelex, etc.) and demonstrates a novel approach \
to AI agent infrastructure: retained-mode UI, PPAA lifecycle, MCP-native \
tool use, persistent memex-backed knowledge.

## Two angles to pursue (not mutually exclusive)

### Angle A: Investment / seed funding

Raise money to go full-time on the platform.

- Target: Elixir-aware VCs, AI agent infrastructure funds, angel investors \
  from the developer-tools space
- Positioning: "Developer tools for the agent-native era" — the thing \
  developers reach for when building AI agents that need a real UI, real \
  persistence, and real local compute
- Assets needed: pitch deck, demo video, traction story (Whiteboard MCP \
  adoption helps), technical differentiation doc
- Milestone: first investor conversations, pre-seed check

### Angle B: Agentic consultancy

Use Merlinex as the foundation for a boutique consultancy that builds \
custom AI agent systems for clients.

- Positioning: "We build real AI agent systems, not chatbots" — using \
  Merlinex as both the platform we deploy and the proof we know how
- Revenue model: project-based engagements, retainers, bespoke agent \
  builds
- Client targets: dev-tools companies, AI-curious enterprises, Elixir \
  shops wanting to move into AI
- Advantages: generates revenue immediately (unlike investor path), \
  validates the platform through paying customers, builds case studies
- Constraint: tension with open-source / founder path — how much of the \
  platform to keep proprietary vs open

## Strategic question for Luke

These aren't mutually exclusive but they do pull in different directions. \
Investment path wants a big vision and hockey-stick story. Consultancy path \
wants proof of customer willingness to pay. Both need credibility — which \
is where Whiteboard MCP and the agent fleet come in.

Marco's job: research both sides, identify concrete next steps for each, \
and flag decision points where Luke needs to choose.

## Next actions (for Marco)

1. Research: list 5-10 Elixir-friendly or AI-infra-focused VCs and angels
2. Research: list 5-10 potential consultancy clients (dev-tools, AI-curious \
   SaaS, Elixir shops)
3. Draft: one-pager pitch deck outline
4. Draft: consultancy positioning doc — "what we build, for whom, why us"
5. Flag to Luke: decision points where he needs to pick a direction
6. Track: any inbound interest, referrals, or warm intros worth pursuing

## Links

- Codebase: ~/workbench/flx/merlinex
- Related portfolio: Whiteboard MCP (credibility builder), GoFish.gallery \
  (revenue base that proves Luke can ship)
"""

case find_by_title.(merlinex_title) do
  nil ->
    tb = Wiki.new(%{
      title: merlinex_title,
      data: merlinex_body,
      tags: ["marco", "marco_knowledge", "opportunity", "investment", "merlinex"]
    })
    IO.puts("✓ Created: #{tb.title}")
    IO.puts("  uuid: #{tb.uuid}")
    IO.puts("  tags: #{Enum.join(tb.tags, ", ")}")

  existing_tb ->
    IO.puts("• Already exists: #{existing_tb.title}")
    IO.puts("  uuid: #{existing_tb.uuid}")
end

IO.puts("")
final = Wiki.find_all(tagged: "marco_knowledge")
IO.puts("=== Done. Marco now has #{length(final)} marco_knowledge tidbits. ===")
