"use strict";

const send = message => window.webkit.messageHandlers.terminal.postMessage(message);

function theme() {
    const style = getComputedStyle(document.documentElement);
    const color = key => style.getPropertyValue(key).trim();
    const palette = {
        foreground: color("--foreground"),
        background: color("--background"),
        cursor: color("--cursor"),
        cursorAccent: color("--background"),
        selectionBackground: color("--selection"),
    };
    for (const name of ["red", "green", "yellow", "blue", "magenta", "cyan"]) {
        const value = color(`--${name}`);
        if (value) palette[name] = value;
    }
    return palette;
}

const term = new Terminal({
    fontFamily: '"SF Mono", Menlo, monospace',
    fontSize: 13,
    lineHeight: 1.2,
    cursorBlink: true,
    macOptionClickForcesSelection: true,
    linkHandler: { activate() {} },
    theme: theme(),
});
const fit = new FitAddon.FitAddon();
const container = document.getElementById("terminal");
term.loadAddon(fit);
term.open(container);

term.onData(data => send({ type: "input", data }));
term.onBinary(data => send({ type: "binary", data: btoa(data) }));

let agentInput = false;
term.attachCustomKeyEventHandler(event => {
    const shiftOnly = event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey;
    if (agentInput && event.key === "Enter" && shiftOnly && !event.isComposing) {
        // Both agent composers accept Ctrl-J even without an extended keyboard protocol.
        event.preventDefault();
        if (event.type === "keydown") term.input("\n", true);
        return false;
    }
    return true;
});

function fitTerminal() {
    if (!container.clientWidth || !container.clientHeight || !fit.proposeDimensions()) return;
    fit.fit();
    send({ type: "size", columns: term.cols, rows: term.rows });
}
new ResizeObserver(fitTerminal).observe(container);
document.fonts.ready.then(fitTerminal);

function setTerminalTheme(themeName) {
    document.documentElement.dataset.theme = themeName;
    term.options.theme = theme();
}

function startTerminal(isAgent, focus) {
    agentInput = isAgent;
    fitTerminal();
    if (focus) term.focus();
    return [term.cols, term.rows];
}

function writeTerminal(base64) {
    const bytes = Uint8Array.from(atob(base64), character => character.charCodeAt(0));
    return new Promise(resolve => term.write(bytes, resolve));
}
