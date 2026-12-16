# Sourced once per tmux window before exec. Keep any existing user startup
# files in their original order, without writing to the user's home directory.
unset AGENT_WORKSPACE_ZDOTDIR AGENT_WORKSPACE_ENV
case "$SHELL" in
    */zsh)
        if [ "${ZDOTDIR+x}" ]; then export AGENT_WORKSPACE_ZDOTDIR="$ZDOTDIR"; fi
        export ZDOTDIR="$AGENT_WORKSPACE_SHELL/zsh"
        ;;
    */bash)
        export PROMPT_COMMAND='if [ -z "${_aw_ready-}" ] && [ -n "${AGENT_WORKSPACE_SHELL-}" ]; then
    _aw_ready=1
    . "$AGENT_WORKSPACE_SHELL/agents.sh"
fi
'"$PROMPT_COMMAND"
        ;;
    */sh)
        if [ "${ENV+x}" ]; then export AGENT_WORKSPACE_ENV="$ENV"; fi
        export ENV="$AGENT_WORKSPACE_SHELL/sh.env"
        ;;
    */fish) exec "$SHELL" -il -C 'source "$AGENT_WORKSPACE_SHELL/agents.fish"' ;;
esac
