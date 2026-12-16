# Restore the user's location before zsh reads the rest of its login files.
if (( ${+AGENT_WORKSPACE_ZDOTDIR} )); then
    export ZDOTDIR="$AGENT_WORKSPACE_ZDOTDIR"
    unset AGENT_WORKSPACE_ZDOTDIR
else
    unset ZDOTDIR
fi
if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
    builtin source "${ZDOTDIR-$HOME}/.zshenv"
fi

# Resolve programs after .zprofile and .zshrc have configured the user's PATH.
function _agent_workspace_setup {
    precmd_functions=( "${(@)precmd_functions:#_agent_workspace_setup}" )
    builtin source "$AGENT_WORKSPACE_SHELL/agents.sh"
    unfunction _agent_workspace_setup
}
precmd_functions+=(_agent_workspace_setup)
