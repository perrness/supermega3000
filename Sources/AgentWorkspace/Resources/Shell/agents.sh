# The functions live in this interactive shell only. Existing functions
# take precedence. "command codex" and "command copilot" bypass them.
if ! typeset -f codex >/dev/null && command -v codex >/dev/null; then
    function codex {
        if [ -x "$AGENT_WORKSPACE_APP" ]; then
            "$AGENT_WORKSPACE_APP" --agent-workspace-run codex "$@"
        else
            command codex "$@"
        fi
    }
fi
if ! typeset -f copilot >/dev/null && command -v copilot >/dev/null; then
    function copilot {
        if [ -x "$AGENT_WORKSPACE_APP" ]; then
            "$AGENT_WORKSPACE_APP" --agent-workspace-run copilot "$@"
        else
            command copilot "$@"
        fi
    }
fi
