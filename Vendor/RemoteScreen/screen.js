(async () => {
    const post = (type, fields = {}) => window.webkit.messageHandlers.remoteScreen.postMessage({ type, ...fields });
    try {
        await window.macToolsVNCReady;
        const screen = document.getElementById("screen");
        const commandKeys = new Set();
        screen.addEventListener("keydown", event => {
            if (event.key === "Meta") commandKeys.add(event.code);
        }, true);
        screen.addEventListener("keyup", event => commandKeys.delete(event.code), true);
        window.addEventListener("blur", () => commandKeys.clear());
        // Some macOS mouse events identify the pressed button only in "button".
        screen.addEventListener("mousedown", event => {
            const mask = [1, 4, 2, 8, 16][event.button];
            if (!event.buttons && mask) {
                Object.defineProperty(event, "buttons", { value: mask });
            }
        }, { capture: true });
        window.startRemoteScreen = (endpoint, ticket) => {
            const rfb = new MacToolsVNC.RFB(screen, endpoint, { shared: true, wsProtocols: [ticket] });
            rfb.scaleViewport = true;
            rfb.background = "#16181b";
            rfb.addEventListener("connect", () => post("connected"));
            rfb.addEventListener("clipboard", event => post("clipboard", { text: event.detail.text }));
            rfb.addEventListener("credentialsrequired", event => post("credentials", { types: event.detail.types }));
            rfb.addEventListener("securityfailure", () => post("securityFailure"));
            rfb.addEventListener("disconnect", event => post("closed", { clean: event.detail.clean }));
            window.remoteScreen = {
                credentials(values) { rfb.sendCredentials(values); },
                clipboard(text) { rfb.clipboardPasteFrom(text); },
                controlKey(key, shifted) {
                    // noVNC maps a held Mac Command key to a remote modifier.
                    // Release it through the same keyboard handler before pasting.
                    const canvas = screen.querySelector("canvas");
                    for (const code of commandKeys) {
                        canvas.dispatchEvent(new KeyboardEvent("keyup", { key: "Meta", code, bubbles: true }));
                    }
                    rfb.sendKey(0xffe3, "ControlLeft", true);
                    if (shifted) rfb.sendKey(0xffe1, "ShiftLeft", true);
                    rfb.sendKey((shifted ? key.toUpperCase() : key).charCodeAt(0), key === "v" ? "KeyV" : "KeyC");
                    if (shifted) rfb.sendKey(0xffe1, "ShiftLeft", false);
                    rfb.sendKey(0xffe3, "ControlLeft", false);
                },
            };
            delete window.startRemoteScreen;
        };
        post("ready");
    } catch {
        post("failure", { message: "Der VNC-Viewer konnte nicht geladen werden." });
    }
})();
