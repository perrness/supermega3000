if not functions -q codex; and command -q codex
    function codex
        if test -x "$AGENT_WORKSPACE_APP"
            "$AGENT_WORKSPACE_APP" --agent-workspace-run codex $argv
        else
            command codex $argv
        end
    end
end
if not functions -q copilot; and command -q copilot
    function copilot
        if test -x "$AGENT_WORKSPACE_APP"
            "$AGENT_WORKSPACE_APP" --agent-workspace-run copilot $argv
        else
            command copilot $argv
        end
    end
end
