#!/bin/zsh
# Start Claude Code with the VisionClaude channel (run on the Mac mini, from this folder).
cd "$(dirname "$0")"
exec claude --dangerously-load-development-channels "server:visionclaude" \
  --allowedTools "mcp__visionclaude__reply" "mcp__visionclaude__edit_message" "Read"
