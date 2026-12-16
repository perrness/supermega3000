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
    for (const name of ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]) {
        palette[name] = color(`--${name}`);
        palette[`bright${name[0].toUpperCase()}${name.slice(1)}`] = color(`--bright-${name}`);
    }
    return palette;
}

const term = new Terminal({
    fontFamily: '"SF Mono", Menlo, monospace',
    fontSize: 13,
    lineHeight: 1.2,
    // Keep ANSI white on light themes and black on dark themes legible.
    minimumContrastRatio: 4.5,
    cursorBlink: true,
    macOptionClickForcesSelection: true,
    linkHandler: { activate() {} },
    theme: theme(),
});
const fit = new FitAddon.FitAddon();
const container = document.getElementById("terminal");
term.loadAddon(fit);
term.open(container);

// The outer margin is also a valid place to click to start typing.
document.addEventListener("mousedown", event => {
    if (!term.element.contains(event.target)) {
        event.preventDefault();
        term.focus();
    }
}, true);
term.textarea.addEventListener("focus", () => send({ type: "focus" }));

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
const resizeObserver = new ResizeObserver(fitTerminal);
resizeObserver.observe(container);
document.fonts.ready.then(fitTerminal);

// A hidden pane keeps rendering at its last PTY size while Review or a
// maximized terminal uses the available space.
function setTerminalVisible(visible) {
    if (visible) {
        resizeObserver.observe(container);
        fitTerminal();
    } else {
        resizeObserver.disconnect();
    }
}

function setTerminalTheme(themeName) {
    document.documentElement.dataset.theme = themeName;
    term.options.theme = theme();
}

function startTerminal(isAgent) {
    agentInput = isAgent;
    fitTerminal();
    return [term.cols, term.rows];
}

function writeTerminal(base64) {
    const bytes = Uint8Array.from(atob(base64), character => character.charCodeAt(0));
    return new Promise(resolve => term.write(bytes, resolve));
}
