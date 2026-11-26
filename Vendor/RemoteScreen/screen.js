// The native side transports RFB bytes over the SSH process's standard streams.
(async () => {
    const post = (type, fields = {}) => window.webkit.messageHandlers.remoteScreen.postMessage({ type, ...fields });
    const channel = {
        readyState: "open",
        protocol: "",
        binaryType: "arraybuffer",
        onerror: null,
        onmessage: null,
        onopen: null,
        onclose: null,
        close() {
            if (this.readyState === "closed") return;
            this.readyState = "closed";
            queueMicrotask(() => this.onclose?.({ code: 1000, reason: "" }));
        },
        send(bytes) {
            for (let offset = 0; offset < bytes.length; offset += 16384) {
                const chunk = bytes.subarray(offset, offset + 16384);
                post("write", { data: btoa(String.fromCharCode(...chunk)) });
            }
        },
    };
    try {
        await window.macToolsVNCReady;
        const screen = document.getElementById("screen");
        // Some macOS mouse events identify the pressed button only in "button".
        screen.addEventListener("mousedown", event => {
            const mask = [1, 4, 2, 8, 16][event.button];
            if (!event.buttons && mask) {
                Object.defineProperty(event, "buttons", { value: mask });
            }
        }, { capture: true });
        const rfb = new MacToolsVNC.RFB(screen, channel, { shared: true });
        rfb.scaleViewport = true;
        rfb.background = "#16181b";
        rfb.addEventListener("connect", () => post("connected"));
        rfb.addEventListener("clipboard", event => post("clipboard", { text: event.detail.text }));
        rfb.addEventListener("credentialsrequired", event => post("credentials", { types: event.detail.types }));
        rfb.addEventListener("securityfailure", () => post("securityFailure"));
        rfb.addEventListener("disconnect", event => post("closed", { clean: event.detail.clean }));
        window.remoteScreen = {
            receive(encoded) {
                if (typeof Uint8Array.fromBase64 === "function") {
                    channel.onmessage?.({ data: Uint8Array.fromBase64(encoded).buffer });
                    return;
                }
                const decoded = atob(encoded);
                const bytes = new Uint8Array(decoded.length);
                for (let index = 0; index < decoded.length; index++) bytes[index] = decoded.charCodeAt(index);
                channel.onmessage?.({ data: bytes.buffer });
            },
            credentials(values) { rfb.sendCredentials(values); },
            clipboard(text) { rfb.clipboardPasteFrom(text); },
            controlKey(key) {
                rfb.sendKey(0xffe3, "ControlLeft", true);
                rfb.sendKey(key === "v" ? 118 : 99, key === "v" ? "KeyV" : "KeyC");
                rfb.sendKey(0xffe3, "ControlLeft", false);
            },
        };
        post("ready");
    } catch {
        post("failure", { message: "Der VNC-Viewer konnte nicht geladen werden." });
    }
})();
